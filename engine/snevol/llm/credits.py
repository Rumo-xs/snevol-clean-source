"""积分制厂商的消耗记账（差分法）。

为什么用差分：CodeBuddy / TRAE / Qoder 这类渠道没有"这次请求扣了多少积分"的接口，
`credits.balances` 只给余额。所以按余额差分记账：

    本轮消耗 = 任务开始前的可用积分 − 任务结束后的可用积分

两个工程上的取舍：

1. **不阻塞回复**。读一次积分要打上游（实测 3–15s），卡在任务结束时不可接受。
   所以结算跑在后台线程里，结果回写到 `credit_ledger`，前端几秒后再取。
2. **before 用最近快照**，不强行在任务开始前再拉一次（那会把每次首字延迟拉长十几秒）。
   代价是"两轮之间别处消耗的积分"会被算进这一轮；账单里同时存了 before/after，
   怀疑时能直接核。首次使用没有快照 → 本轮记不上，下一轮就有基线了。

渠道口径：
- 直连厂商（provider 的 `quirks.vendor`）→ 精确到账号
- JetHub 网关（provider = jethub）→ 宿主内部自己选号，我们只能按"渠道汇总"记，
  `account_id` 记为 `*`
"""

from __future__ import annotations

import asyncio
import threading
import time
import uuid
from typing import Any

from ..store import db
from . import jethub_rpc

# 直连 vendor → JetHub 渠道名（查积分统一走宿主，它已经实现了各家的积分接口）
VENDOR_CHANNEL = {
    "codebuddy": "buddy",
    "workbuddy": "workbuddy",
    "trae": "trae",
    "opencode": "opencode",
    "qoder": "qodercn",
}

# 一次积分查询最多等这么久；超时就放弃本轮记账，绝不拖住别的任务
_READ_TIMEOUT = 20.0


def channel_for(spec_id: str, quirks: dict[str, Any] | None = None) -> str:
    """provider → JetHub 渠道名。返回空串表示这家不按积分记账。"""
    quirks = quirks or {}
    vendor = str(quirks.get("vendor") or "").strip()
    if vendor:
        return VENDOR_CHANNEL.get(vendor, "")
    if spec_id == "jethub":
        # 网关是聚合的：按渠道汇总记，账号维度记 `*`
        channel = str(quirks.get("channel") or "").strip()
        return channel
    return ""


def channel_of(spec: Any, model: Any) -> str:
    """provider + model → 计费渠道。

    为什么要看 model：走 JetHub 网关时渠道写在**模型名**里（`buddy/deepseek-v4.1-flash`），
    厂商级的 quirks 里没有 `channel` 字段。只按 provider 判会把 jethub 判成
    「不计积分」，于是 Agent 烧掉的所有积分一条账单都没有 —— 这就是
    「记账机制失败」的主因。
    """
    channel = channel_for(str(getattr(spec, "id", "")),
                          getattr(spec, "quirks", None) or {})
    if channel:
        return channel
    if getattr(spec, "id", "") == "jethub":
        mid = str(getattr(model, "api_model", "") or getattr(model, "id", "") or "")
        head, sep, _tail = mid.partition("/")
        return head if sep and head else ""
    return ""


def _read_balances(channel: str) -> list[dict[str, Any]]:
    """同步读一次某渠道所有账号的积分（侧载/后台线程里用）。"""

    async def _go() -> list[dict[str, Any]]:
        value = await jethub_rpc.call("credits.balances", {"provider": channel},
                                      timeout=_READ_TIMEOUT)
        out = []
        for acc in (value or {}).get("accounts") or []:
            if not isinstance(acc, dict):
                continue
            balance = acc.get("balance") or {}
            packages = balance.get("packages") or []
            available = round(sum(float(p.get("remaining") or 0) for p in packages), 4)
            # `used` 是每个包"累计已用"，单调递增 —— 签到只会加新包，不会把老包的
            # used 减回去。拿它做差分，就不会被"领了积分"干扰（余额差分则必须放弃本轮）。
            used_total = round(sum(float(p.get("used") or 0) for p in packages), 4)
            out.append({
                "account_id": str(acc.get("accountId") or acc.get("id") or ""),
                "nickname": str(acc.get("nickname") or ""),
                "available": available,
                "used_total": used_total,
            })
        return out

    try:
        return asyncio.run(_go())
    except Exception:  # noqa: BLE001 - 记账失败不许影响主流程
        return []


def snapshot(channel: str) -> list[dict[str, Any]]:
    """刷新该渠道的快照并落库（侧载 / 手动刷新积分时调用）。"""
    rows = _read_balances(channel)
    for row in rows:
        db.put_snapshot(channel, row["account_id"], row["nickname"], row["available"],
                        row.get("used_total") or 0.0)
    return rows


def _snap_value(snap: dict[str, Any] | None, field: str) -> float | None:
    if snap is None:
        return None
    value = snap.get(field)
    # -1 是"未知"哨兵（见 db.put_snapshot）：不能当 0 用，否则会算出一个假消耗
    if value is None or (field == "used_total" and float(value) < 0):
        return None
    return float(value)


def _before_for(channel: str, account_id: str, field: str = "used_total") -> float | None:
    """取基线。`field = used_total` 优先（单调），退化时才用 available。"""
    if account_id and account_id != "*":
        return _snap_value(db.get_snapshot(channel, account_id), field)
    total = None
    for acc in _cached_accounts(channel):
        v = _snap_value(db.get_snapshot(channel, acc), field)
        if v is not None:
            total = (total or 0.0) + v
    return total


def _cached_accounts(channel: str) -> list[str]:
    """从快照表里已有记录反推该渠道有哪些账号。"""
    try:
        conn = db.connect()
        rows = conn.execute(
            "SELECT account_id FROM credit_snapshot WHERE channel=?", (channel,)
        ).fetchall()
        return [str(r["account_id"]) for r in rows]
    except Exception:  # noqa: BLE001
        return []


def settle(*, run_id: int, channel: str, account_id: str = "", account_nickname: str = "",
           provider: str, model: str, task: str, project_id: str) -> dict[str, Any] | None:
    """任务结束后结算。

    口径优先级：
    1. **used 累加差**（首选）。每个订阅包自带"累计已用"，它单调递增 —— 签到/赠送
       只会新增包，不会把老包的 used 减回去，所以这个差值就是本轮真实消耗。
    2. 余额差（兜底）。老渠道或没有 used 字段时用；缺点是期间签到会把它算成负数，
       这种轮次只能放弃（不记负收益）。

    账号定位优先用昵称：直连时拿到的是凭据里的 nickname，账单键却是 JetHub 的
    accountId，两者靠 `credits.balances` 的返回对齐。
    """
    if not channel or run_id <= 0:
        return None
    rows = _read_balances(channel)
    if not rows:
        return None

    target: dict[str, Any] | None = None
    if account_nickname:
        target = next((r for r in rows if r["nickname"] == account_nickname), None)
    if target is None and account_id and account_id != "*":
        target = next((r for r in rows if r["account_id"] == account_id), None)

    if target is not None:
        key_account, nickname = target["account_id"], target["nickname"]
        after_avail = float(target["available"])
        after_used = float(target.get("used_total") or 0.0)
    else:
        # 归不到具体账号（走网关时宿主内部选号）：记在渠道汇总下
        key_account, nickname = "*", f"{channel} 全部账号"
        after_avail = round(sum(float(r["available"]) for r in rows), 4)
        after_used = round(sum(float(r.get("used_total") or 0) for r in rows), 4)

    before_avail = _before_for(channel, key_account if key_account != "*" else "*",
                               "available")
    before_used = _before_for(channel, key_account if key_account != "*" else "*",
                              "used_total")

    for row in rows:
        db.put_snapshot(channel, row["account_id"], row["nickname"], row["available"],
                        row.get("used_total") or 0.0)

    used: float | None = None
    if before_used is not None and after_used >= before_used - 1e-6:
        delta = round(after_used - before_used, 4)
        if delta > 0:
            used = delta
    if used is None and before_avail is not None and after_avail <= before_avail + 1e-6:
        delta = round(before_avail - after_avail, 4)
        if delta > 0:
            used = delta
    if used is None:
        # 既没有 used 基线、余额也没降（多半是刚签到）—— 本轮不记，别记成 0 或负数
        return None

    db.put_ledger(run_id=run_id, channel=channel, account_id=key_account,
                  nickname=nickname or "", provider=provider, model=model, task=task,
                  project_id=project_id, before_amt=before_avail or 0.0,
                  after_amt=after_avail, used=used)
    return {"before": before_avail or 0.0, "after": after_avail, "used": used}


def settle_async(**kwargs: Any) -> None:
    """后台结算。fire-and-forget，异常吞掉 —— 记账不该让一次写作失败。"""

    def run() -> None:
        try:
            settle(**kwargs)
        except Exception:  # noqa: BLE001
            pass

    threading.Thread(target=run, name=f"credit-{uuid.uuid4().hex[:6]}", daemon=True).start()


def ledger(channel: str = "", account_id: str = "", limit: int = 20,
           include_pool: bool = True) -> dict[str, Any]:
    return db.credit_ledger(channel=channel, account_id=account_id, limit=limit,
                            include_pool=include_pool)


def run_entry(run_id: int) -> dict[str, Any] | None:
    return db.run_credits(run_id)


def now_ts() -> float:
    return time.time()
