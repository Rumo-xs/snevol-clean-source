"""JetHub 分区的后端：把宿主 RPC 收成前端能直接用的形状。

三条硬规矩：

1. **凭据不出引擎。** `gateway.getEnabled` 和 `backup.export` 都带明文令牌，
   这里一律遮掉或改成落盘路径，Flutter 侧拿不到明文。
2. **签到是外部动作。** `credits.claimAll` 会真去上游领积分，接口不做二次确认
   （用户要求直接点），前端点一次就执行一次。
3. **汇总不因为一路失败就整页 500**：`call_safe` 兜住，缺的字段给空值。
"""

from __future__ import annotations

import asyncio
import time
from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel

from ..llm import credits as credits_mod
from ..llm import jethub_rpc
from ..llm import jethub_sidecar
from ..llm.jethub_rpc import JethubError, call, call_cached, call_safe, drop_cache, mask_key
from ..paths import CONFIG_DIR

# 渠道中文名。宿主自己只给 id，界面上要中文。
CHANNEL_LABELS: dict[str, str] = {
    "buddy": "CodeBuddy（腾讯）",
    "workbuddy": "WorkBuddy（国际版）",
    "codearts": "CodeArts（华为云）",
    "trae": "TRAE（字节）",
    "qoder": "Qoder",
    "qodercn": "Qoder（中国版）",
    "opencode": "OpenCode",
    "aggregate": "聚合（aggregate）",
    "jet-hub-auto": "整池自动（jet-hub-auto）",
    "lobsterai": "LobsterAI（有道）",
    "cline": "Cline",
    "loomy": "Loomy（讯飞）",
    "raccoon": "Raccoon（商汤）",
    "minimax": "MiniMax",
    "zcode": "ZCode",
    "gemini": "Gemini",
}

# 目录里排除的渠道：模型条目仍在宿主里，但引擎不收进候选（实测必败）。
EXCLUDED = jethub_sidecar.EXCLUDED_PROVIDERS

# 宿主 `account.create` 真实支持的分支（从 bundle 的条件链读出来的，不是猜的）：
#   productById(provider) → buddy / workbuddy；
#   然后是 codearts / lobsterai / isQoderFamily(qoder,qodercn) / trae / cline /
#   loomy / raccoon / minimax / zcode / gemini；其余一律 `unknown provider`。
# 不在这个表里的渠道（opencode、aggregate…）用静态 API Key，根本没有浏览器登录。
LOGIN_SUPPORTED = {
    "buddy", "workbuddy", "codearts", "lobsterai", "qoder", "qodercn",
    "trae", "cline", "loomy", "raccoon", "minimax", "zcode", "gemini",
}

# 快照超过这个时间，前端可以「静默刷新」一次（不弹提示、不挡操作）。
# 取 60 秒：一屏看几十秒不会反复打上游，重新进来又能看到新数字。
CREDIT_STALE_SEC = 60

# 单渠道签到的上限。原来给 120 秒且串行，一个渠道卡住整轮就跟着卡。
CLAIM_TIMEOUT = 30.0
CLAIM_CONCURRENCY = 4

# 成长任务一轮在宿主里单账号就要 90–270s（宿主源码注释原话），给它宽一点，
# 但仍然是「有上限」，超时就把这一路标失败，而不是让整轮悬着。
GROW_TIMEOUT = 300.0
GROW_BUDGET_MS = 240_000
GROW_CONCURRENCY = 2

# 签到跑在后台任务里：一次可能几分钟，拿 HTTP 请求干等只会被前端的
# 90 秒超时砍掉，然后显示一句「宿主未响应」——这才是「签个到像卡死」的真因。
_CHECKIN_JOBS: dict[str, dict[str, Any]] = {}
_CHECKIN_KEEP = 8


class CheckinBody(BaseModel):
    channel: str = ""
    # 成长中心任务：宿主自己注明「单账号 90–270s、全串行、任务间节流」，
    # 所以默认**不做**（`runTasks:false` 就是宿主的日常签到口径）。
    # 想领那份积分要显式要，而且必须走后台任务，不能拿 HTTP 请求干等。
    grow: bool = False


class CreateBody(BaseModel):
    channel: str


class PollBody(BaseModel):
    channel: str
    account_id: str


class DeleteAccountBody(BaseModel):
    channel: str = ""
    account_id: str


def _fail(exc: JethubError) -> HTTPException:
    status = 503 if exc.code == "offline" else 400
    return HTTPException(status_code=status, detail=str(exc))


async def _gather_core() -> tuple[list[str], dict[str, Any], dict[str, Any], dict[str, Any], dict[str, Any]]:
    """一次把 渠道顺序 / 状态 / 网关 / 备份 / 签到 拿到手。

    顺序很关键：status 要 providers 列表，所以先 order；其余四个互不依赖，
    用 gather 并发。四个都走 3 秒 TTL 缓存 —— 页面一次刷新会连着问好几遍，
    缓存让第二遍几乎零成本。
    """
    value = await call_cached("provider.getOrder", {})
    order = (value or {}).get("order") if isinstance(value, dict) else None
    order_list = [str(x) for x in order] if isinstance(order, list) else []

    status_value, gateway, backup, auto = await asyncio.gather(
        call_cached("provider.status", {"providers": order_list}),
        call_cached("gateway.getEnabled", {}),
        call_cached("backup.status", {}),
        call_cached("usage.autoCheckin", {}),
    )
    statuses = (status_value or {}).get("statuses") if isinstance(status_value, dict) else None
    return (
        order_list,
        statuses if isinstance(statuses, dict) else {},
        gateway or {},
        backup or {},
        auto or {},
    )


def _channel_row(pid: str, status: dict[str, Any]) -> dict[str, Any]:
    models = status.get("models") or {}
    accounts = status.get("accounts") or {}
    return {
        "id": pid,
        "label": CHANNEL_LABELS.get(pid, pid),
        "accounts": int(accounts.get("total") or 0),
        "enabled_accounts": int(accounts.get("enabled") or 0),
        "models": int(models.get("total") or 0),
        "disabled_models": int(models.get("disabled") or 0),
        "closed": bool(status.get("closed")),
        "excluded": pid in EXCLUDED,
        # 界面据此决定「＋ 新建账号」能不能点 —— 点了只会得到
        # `HTTP 400 unknown provider`，那种错误不该让用户看到。
        "login_supported": pid in LOGIN_SUPPORTED,
    }


_EXPORTED_CACHE: dict[str, Any] = {"ts": 0.0, "key": "", "value": 0}


def _exported_count(key: str) -> int:
    """网关此刻真的导出多少模型。

    走的是普通 HTTP（不是 RPC），每次新建连接在本机要 ~250ms；而它只影响
    顶部那行统计，没必要每次刷新都付这个钱。3 秒内复用。
    """
    now = time.monotonic()
    if _EXPORTED_CACHE["key"] == key and now - _EXPORTED_CACHE["ts"] < 3.0:
        return int(_EXPORTED_CACHE["value"])
    count = 0
    try:
        doc = jethub_sidecar._http_get(  # noqa: SLF001 - 同包内部复用
            f"http://127.0.0.1:{jethub_sidecar.GW_PORT}/v1/models", key, timeout=8.0
        )
        count = len(doc.get("data") or [])
    except Exception:  # noqa: BLE001 - 统计失败不该让汇总页 500
        count = 0
    _EXPORTED_CACHE.update(ts=now, key=key, value=count)
    return count


def _summary_payload(order: list[str], statuses: dict[str, Any], gateway: dict[str, Any],
                     backup: dict[str, Any], auto: dict[str, Any]) -> dict[str, Any]:
    """汇总体。overview 与 summary 共用，避免两份字段漂移。"""
    models = sum(int((s.get("models") or {}).get("total") or 0) for s in statuses.values())
    accounts = sum(int((s.get("accounts") or {}).get("total") or 0) for s in statuses.values())
    addr = gateway.get("address") or {}
    key = (gateway.get("apiKey") or {}).get("value") or ""

    # 「声明了多少模型」和「网关此刻真的导出多少」是两回事：
    # 渠道没账号时宿主仍列表(声明)，但 /v1/models 只导出可路由的那几条。
    # 界面要的是后者 —— 前者会让人以为一堆模型可用，实际全是 401。
    exported = _exported_count(key)

    return {
        "ok": True,
        "host": {
            "root": str(jethub_sidecar.host.root()),
            "ready": jethub_sidecar.active(),
            "rpc_port": jethub_sidecar.RPC_PORT,
        },
        "gateway": {
            "enabled": bool(gateway.get("enabled")),
            "running": bool(gateway.get("running")),
            "host": addr.get("host") or "127.0.0.1",
            "port": int(addr.get("port") or jethub_sidecar.GW_PORT),
            "key_masked": mask_key(key),
        },
        "catalog": {"models": exported, "declared": models, "channels": len(statuses)},
        "accounts": {"total": accounts, "backup": int(backup.get("accounts") or 0)},
        "auto_checkin": auto if isinstance(auto, dict) else {},
    }


def _job_new(channels: list[str], grow: bool) -> dict[str, Any]:
    jid = f"ck-{time.time_ns()}"
    job: dict[str, Any] = {
        "id": jid,
        "mode": "grow" if grow else "claim",
        "channels": list(channels),
        "state": "running",
        "started": time.time(),
        "claimed": 0,
        "skipped": 0,
        "results": [],
        "error": "",
        "task": None,
    }
    _CHECKIN_JOBS[jid] = job
    if len(_CHECKIN_JOBS) > _CHECKIN_KEEP:
        olds = sorted(_CHECKIN_JOBS, key=lambda k: _CHECKIN_JOBS[k]["started"])
        for old in olds[:-_CHECKIN_KEEP]:
            _CHECKIN_JOBS.pop(old, None)
    return job


async def _run_checkin(jid: str, channels: list[str], grow: bool) -> None:
    """后台跑签到。逐渠道并发，任何一路失败只记那一行，不影响别人。"""
    job = _CHECKIN_JOBS.get(jid)
    if job is None:
        return
    sem = asyncio.Semaphore(GROW_CONCURRENCY if grow else CLAIM_CONCURRENCY)
    timeout = GROW_TIMEOUT if grow else CLAIM_TIMEOUT
    extra: dict[str, Any] = (
        {"runTasks": True, "budgetMs": GROW_BUDGET_MS} if grow else {"runTasks": False}
    )

    async def one(pid: str) -> dict[str, Any]:
        t0 = time.time()
        async with sem:
            try:
                value = await call("credits.claimAll", {"provider": pid, **extra},
                                   timeout=timeout)
            except JethubError as exc:
                msg = str(exc)
                # 「这个渠道没有签到实现」不是失败，是它本来就没有签到入口
                # （opencode 这类匿名/静态 Key 渠道）。画成红字只会让人以为坏了。
                if "unsupported provider" in msg or "claimUnavailableReason" in msg:
                    return {"channel": pid, "label": CHANNEL_LABELS.get(pid, pid),
                            "ok": True, "skipped": True, "claimed": 0,
                            "message": "该渠道不支持签到",
                            "elapsed_ms": int((time.time() - t0) * 1000)}
                if exc.code == "offline":
                    msg = f"超过 {int(timeout)} 秒没有回音（上游仍在跑的话，过几分钟再刷新积分）"
                return {"channel": pid, "label": CHANNEL_LABELS.get(pid, pid),
                        "ok": False, "message": msg,
                        "elapsed_ms": int((time.time() - t0) * 1000)}
        summ = (value or {}).get("summary") or {}
        return {
            "channel": pid,
            "label": CHANNEL_LABELS.get(pid, pid),
            "ok": True,
            "claimed": int(summ.get("claimed") or 0),
            "summary": summ,
            "elapsed_ms": int((time.time() - t0) * 1000),
        }

    try:
        lines = list(await asyncio.gather(*(one(c) for c in channels)))
    except asyncio.CancelledError:
        job["state"] = "error"
        job["error"] = "已取消（引擎在退出？）"
        raise
    except Exception as exc:  # noqa: BLE001 - 后台任务不能把异常留给事件循环
        job["state"] = "error"
        job["error"] = f"{type(exc).__name__}: {exc}"
        return

    job["results"] = lines
    job["claimed"] = sum(int(l.get("claimed") or 0) for l in lines if l.get("ok"))
    job["skipped"] = sum(1 for l in lines
                         if l.get("skipped") or (l.get("ok") and not l.get("claimed")))
    job["state"] = "done"
    drop_cache("credits.")
    drop_cache("account.list")


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/jethub/overview")
    async def overview() -> dict[str, Any]:
        """一次拿全：汇总 + 渠道表。

        前端以前要串行发 summary → channels → accounts 三次请求，每次一个
        冷连接 ≈250ms（Windows 延迟 ACK），加上后端每层重复问 order/status，
        一屏要等两秒多。合成一个接口 + 连接复用 + 短缓存后，一次往返就够。
        """
        order, statuses, gateway, backup, auto = await _gather_core()
        return {
            "ok": True,
            "summary": _summary_payload(order, statuses, gateway, backup, auto),
            "channels": [_channel_row(pid, statuses.get(pid) or {})
                         for pid in order if pid in statuses],
        }

    @router.get("/v1/jethub/summary")
    async def summary() -> dict[str, Any]:
        order, statuses, gateway, backup, auto = await _gather_core()
        return _summary_payload(order, statuses, gateway, backup, auto)

    @router.get("/v1/jethub/channels")
    async def channels(with_credits: int = 0) -> dict[str, Any]:
        order, statuses, _, _, _ = await _gather_core()
        rows = [_channel_row(pid, statuses.get(pid) or {}) for pid in order if pid in statuses]
        if with_credits:
            for row in rows:
                if row["accounts"] == 0:
                    row["credits"] = 0
                    continue
                bal = await call_safe("credits.balances", {"provider": row["id"]}, timeout=30.0)
                total = 0
                for acc in (bal or {}).get("accounts") or []:
                    total += int(((acc.get("balance") or {}).get("total")) or 0)
                row["credits"] = total
        return {"ok": True, "channels": rows}

    @router.get("/v1/jethub/accounts")
    async def accounts(channel: str, credits: int = 0) -> dict[str, Any]:
        """账号列表。

        积分有两条路：
        - `credits=0`（默认）**不打上游**，但也不再回 null —— 回上一次落库的快照，
          带 `credits_age`（秒）。界面因此能直接显示数字 + 「3 分钟前」，
          而不是每次都让用户点「刷新积分」。
        - `credits=1` 真去打上游（0.5–15s），结果同时写进快照。
        """
        try:
            value = await call_cached("account.list", {"provider": channel})
        except JethubError as exc:
            raise _fail(exc) from exc
        raw = (value or {}).get("accounts") or []
        queried = bool(credits)
        bal = (
            await call_safe("credits.balances", {"provider": channel}, timeout=40.0) or {}
            if queried
            else {}
        )
        by_id = {str(a.get("accountId") or ""): a for a in bal.get("accounts") or []}

        from ..store import db as _db

        snapshots = _db.snapshots_for(channel)
        now = time.time()

        out = []
        for acc in raw:
            aid = str(acc.get("id") or "")
            credit = by_id.get(aid) or {}
            balance = credit.get("balance") or {}
            known = bool(balance)
            snap = snapshots.get(aid) or {}

            # ⚠️ 必须先算完再截断：`available` 是所有订阅包 remaining 之和。
            # 之前把 packages 截到前几条再求和，前几条恰好全是过期包（remaining=0），
            # 于是"可用积分"被算成 0 —— 而 balance.total 明明是 1000。
            all_pkgs = balance.get("packages") or []
            available = round(sum(float(p.get("remaining") or 0) for p in all_pkgs), 2)
            used_total = round(sum(float(p.get("used") or 0) for p in all_pkgs), 2)
            active = [p for p in all_pkgs if p.get("active")]

            # 展示用：还有余量的排前面，其次活跃包，最后才是用完/过期的
            ordered = sorted(
                all_pkgs,
                key=lambda p: (not (p.get("remaining") or 0) > 0, not p.get("active"),
                               -(float(p.get("remaining") or 0))),
            )[:8]
            packages = [
                {
                    "name": p.get("name") or "",
                    "remaining": round(float(p.get("remaining") or 0), 2),
                    "total": float(p.get("total") or 0),
                    "used": float(p.get("used") or 0),
                    "active": bool(p.get("active")),
                    "cycle_end": p.get("cycleEndTime") or "",
                    "expired": bool(p.get("expiredTime")),
                }
                for p in ordered
            ]

            total = balance.get("total")
            if known:
                # 顺手把快照落库：这就是"这一轮开始前的基线"，也是下次开页面的首屏数字。
                _db.put_snapshot(channel, aid, str(acc.get("nickname") or aid), available,
                                 used_total, total if isinstance(total, (int, float)) else available,
                                 len(all_pkgs))
                source = "live"
                age = 0.0
                total_amt = total if isinstance(total, (int, float)) else available
                pkg_count = len(all_pkgs)
                avail_amt = available
            elif snap:
                # 没查就回上次的数字。source/age 让界面能标注「3 分钟前」，
                # 而不是把旧数字冒充成实时值。
                source = "snapshot"
                age = round(max(0.0, now - float(snap.get("ts") or now)), 1)
                total_amt = float(snap.get("total_amt") or 0) or float(snap.get("available") or 0)
                avail_amt = float(snap.get("available") or 0)
                pkg_count = int(snap.get("pkg_count") or 0)
            else:
                source = ""
                age = None
                total_amt = None
                avail_amt = None
                pkg_count = 0

            out.append(
                {
                    "id": aid,
                    "nickname": str(acc.get("nickname") or aid),
                    "enabled": bool(acc.get("enabled")),
                    "refreshable": bool(acc.get("refreshable")),
                    "expires_at": int(acc.get("expiresAt") or 0),
                    # 两个都保留小数：有的账号是 3052.22，取整会越看越不对
                    "credits": round(float(total_amt), 2) if total_amt is not None else None,
                    "available": round(float(avail_amt), 2) if avail_amt is not None else None,
                    "package_count": pkg_count,
                    "active_count": len(active) if known else 0,
                    "packages": packages if known else [],
                    # 这个数是实时查的、还是上次落库的；界面据此决定要不要静默刷新
                    "credits_source": source,
                    "credits_age": age,
                }
            )
        return {
            "ok": True,
            "channel": channel,
            "queried": queried,
            "stale_after": CREDIT_STALE_SEC,
            "accounts": out,
        }

    @router.post("/v1/jethub/checkin")
    async def checkin(body: CheckinBody) -> dict[str, Any]:
        """发起签到，立刻返回 job_id；结果用 `GET /v1/jethub/checkin/{job_id}` 取。

        为什么要改成后台任务：宿主做「成长中心任务」时单账号要 90–270 秒，
        串行多个账号更久。以前是同步 await，前端 90 秒超时先到，用户看到的是
        「签到失败：Host 未响应」——而其实上游还在跑、积分最后也到账了。

        默认只做签到（`runTasks:false`，和宿主自己的每日自动签到同一口径，1–3 秒）；
        `grow=true` 才连成长任务一起领。
        """
        try:
            if body.channel:
                channels = [body.channel]
            else:
                order, statuses, _, _, _ = await _gather_core()
                channels = [
                    pid for pid in order
                    if int((statuses.get(pid) or {}).get("accounts", {}).get("total") or 0) > 0
                ]
            if not channels:
                return {"ok": True, "job_id": "", "channels": [], "state": "done",
                        "claimed": 0, "results": [], "elapsed_ms": 0}

            job = _job_new(channels, body.grow)
            job["task"] = asyncio.create_task(_run_checkin(job["id"], channels, body.grow))
            return {
                "ok": True,
                "job_id": job["id"],
                "state": "running",
                "mode": "grow" if body.grow else "claim",
                "channels": channels,
                # 前端据此决定「大概要等多久」的文案
                "expected_seconds": 3 if not body.grow else 90 * len(channels),
            }
        except JethubError as exc:
            raise _fail(exc) from exc

    @router.get("/v1/jethub/checkin/{job_id}")
    async def checkin_status(job_id: str) -> dict[str, Any]:
        job = _CHECKIN_JOBS.get(job_id)
        if job is None:
            raise HTTPException(status_code=404, detail="签到任务不存在（引擎可能重启过）")
        return {
            "ok": job["state"] != "error",
            "job_id": job_id,
            "state": job["state"],
            "mode": job["mode"],
            "channels": job["channels"],
            "claimed": job["claimed"],
            "skipped_channels": job["skipped"],
            "results": job["results"],
            "error": job["error"],
            "elapsed_ms": int((time.time() - job["started"]) * 1000),
        }

    @router.post("/v1/jethub/account/create")
    async def account_create(body: CreateBody) -> dict[str, Any]:
        """开一次登录会话，返回要外跳的 URL 与 accountId（前端轮询 login.poll 等回填）。

        不支持浏览器登录的渠道（opencode / aggregate …，用的是静态 API Key）在这里
        就拦掉：直接透传宿主会得到 `HTTP 400 · unknown provider: opencode`，
        用户既看不懂也做不了什么。
        """
        if body.channel not in LOGIN_SUPPORTED:
            label = CHANNEL_LABELS.get(body.channel, body.channel)
            raise HTTPException(
                status_code=400,
                detail=(f"「{label}」不支持浏览器登录：它用的是静态 API Key，"
                        f"在「模型」页填 key 即可，不需要账号。"),
            )
        try:
            value = await call("account.create", {"provider": body.channel}, timeout=40.0)
        except JethubError as exc:
            raise _fail(exc) from exc
        return {"ok": True, "account_id": (value or {}).get("accountId") or "",
                "login_url": (value or {}).get("loginUrl") or ""}

    @router.post("/v1/jethub/login/poll")
    async def login_poll(body: PollBody) -> dict[str, Any]:
        try:
            value = await call("login.poll",
                               {"accountId": body.account_id, "provider": body.channel},
                               timeout=30.0)
        except JethubError as exc:
            raise _fail(exc) from exc
        return {"ok": True, "poll": value or {}}

    @router.post("/v1/jethub/account/delete")
    async def account_delete(body: DeleteAccountBody) -> dict[str, Any]:
        """删掉一个账号。

        主要用途是**清理登录失败留下的空壳**：点「新建账号」会在宿主里先建一条
        记录（昵称等于 id、refreshable=false），登录没走完就永远停在那儿，
        列表里看起来像"多了一个用不了的账号"。轮询超时后前端会调这里收尾。
        """
        try:
            await call("account.delete", {"accountId": body.account_id})
        except JethubError as exc:
            raise _fail(exc) from exc
        drop_cache("account.list")
        return {"ok": True, "account_id": body.account_id}

    @router.get("/v1/credits/ledger")
    async def credits_ledger(channel: str = "", account_id: str = "", limit: int = 20,
                             include_pool: int = 1) -> dict[str, Any]:
        """积分账单：按 渠道 / 账号 过滤，带合计。

        记账方式是差分（任务前后余额相减），一次任务一条；见 llm/credits.py。
        `include_pool=1`（默认）会把网关写的「渠道汇总」行一起带上 ——
        走 JetHub 网关时宿主内部选号，扣的分记在 `*` 上，
        只按账号过滤会让账号卡下面的账单永远是空的。
        """
        data = credits_mod.ledger(channel=channel, account_id=account_id, limit=limit,
                                  include_pool=bool(include_pool))
        return {"ok": True, **data}

    @router.get("/v1/credits/run/{run_id}")
    async def credits_for_run(run_id: int) -> dict[str, Any]:
        """某一次调用消耗了多少积分。结算是后台异步的，前端要轮询几次。"""
        entry = credits_mod.run_entry(run_id)
        if entry is None:
            return {"ok": True, "run_id": run_id, "pending": True}
        return {
            "ok": True,
            "run_id": run_id,
            "pending": False,
            "used": round(float(entry["used"]), 2),
            "before": round(float(entry["before_amt"]), 2),
            "after": round(float(entry["after_amt"]), 2),
            "account_id": entry["account_id"],
            "nickname": entry["nickname"],
            "channel": entry["channel"],
        }

    @router.get("/v1/jethub/gateway")
    async def gateway() -> dict[str, Any]:
        value = await call_safe("gateway.getEnabled", {}) or {}
        addr = value.get("address") or {}
        return {
            "ok": True,
            "enabled": bool(value.get("enabled")),
            "running": bool(value.get("running")),
            "blocked_by_env": bool(value.get("blockedByEnv")),
            "host": addr.get("host") or "127.0.0.1",
            "port": int(addr.get("port") or jethub_sidecar.GW_PORT),
            "key_masked": mask_key((value.get("apiKey") or {}).get("value") or ""),
        }

    @router.post("/v1/jethub/backup/export")
    async def backup_export() -> dict[str, Any]:
        """导出凭据备份到运行态目录，只回路径 —— 内容里是明文令牌，绝不下发。"""
        try:
            value = await call("backup.export", {}, timeout=60.0)
        except JethubError as exc:
            raise _fail(exc) from exc
        payload = (value or {}).get("payload")
        if not isinstance(payload, dict):
            raise HTTPException(status_code=502, detail="宿主没有返回备份内容")
        target = CONFIG_DIR / "backups" / f"jethub-{time.strftime('%Y%m%d-%H%M%S')}.json"
        target.parent.mkdir(parents=True, exist_ok=True)
        import json as _json

        target.write_text(_json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        return {"ok": True, "path": str(target), "accounts": len(payload.get("credentials") or {})}

    return router
