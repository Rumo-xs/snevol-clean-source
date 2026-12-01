"""JetHub 账号接口的三条契约（不打真上游，全部用假宿主）。

1. **打开页面就有数字**：`credits=0` 不能回 null，要回上次落库的快照 + `credits_age`，
   否则界面只能画「— / 点刷新积分」，用户被迫每次手点。
2. **签到并发**：多渠道不能串行相加；单渠道要有上限，一个卡住不许整轮卡死。
3. **不支持登录的渠道要早拒**：宿主对 opencode 只会回 `unknown provider`，
   那种错误不该透到界面上。

做法是把 `routes_jethub` 里引用到的 RPC 函数换成本地假的 —— 它按名字导入了
`call` / `call_cached` / `call_safe`，所以改模块属性即可。
"""

from __future__ import annotations

import asyncio
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-jethub-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from fastapi import HTTPException  # noqa: E402

from snevol.api import routes_jethub as rj  # noqa: E402
from snevol.store import db  # noqa: E402


def _balances(accounts: list[dict]) -> dict:
    return {"accounts": accounts}


def _acct(aid: str, remaining: float, total: float) -> dict:
    return {
        "accountId": aid,
        "balance": {
            "total": total,
            "packages": [
                {"name": "月度包", "remaining": remaining, "total": total,
                 "used": total - remaining, "active": True},
            ],
        },
    }


class _FakeHost:
    """最小宿主替身：只实现接口用到的那几个方法。"""

    def __init__(self, *, delay: float = 0.0) -> None:
        self.delay = delay
        self.calls: list[tuple[str, dict]] = []

    async def call(self, method: str, payload=None, timeout: float = 25.0):
        self.calls.append((method, payload or {}))
        if method == "credits.claimAll":
            await asyncio.sleep(self.delay)
            return {"summary": {"claimed": 1, "alreadyClaimed": 0, "failed": 0}}
        if method == "provider.getOrder":
            return {"order": ["buddy", "opencode"]}
        if method == "provider.status":
            return {"statuses": {"buddy": {"accounts": {"total": 2}},
                                 "opencode": {"accounts": {"total": 1}}}}
        if method == "account.list":
            return {"accounts": [
                {"id": "buddy-a", "nickname": "空", "enabled": True},
                {"id": "buddy-b", "nickname": "时夏蝉鸣", "enabled": True},
            ]}
        if method == "credits.balances":
            return _balances([_acct("buddy-a", 640.5, 1000), _acct("buddy-b", 120, 300)])
        return {}

    async def call_cached(self, method: str, payload=None, ttl: float = 3.0,
                          timeout: float = 25.0):
        return await self.call(method, payload, timeout)

    async def call_safe(self, method: str, payload=None, timeout: float = 25.0):
        return await self.call(method, payload, timeout)


class JethubCreditsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.host = _FakeHost()
        self._orig = (rj.call, rj.call_cached, rj.call_safe, rj._gather_core)
        rj.call = self.host.call
        rj.call_cached = self.host.call_cached
        rj.call_safe = self.host.call_safe
        db.connect()
        # 清掉这个渠道的旧快照，保证用例之间不串
        conn = db.connect()
        conn.execute("DELETE FROM credit_snapshot WHERE channel='buddy'")
        conn.commit()

    def tearDown(self) -> None:
        rj.call, rj.call_cached, rj.call_safe, rj._gather_core = self._orig

    def _accounts(self, credits: int) -> dict:
        handler = [r.endpoint for r in rj.create_router(lambda: None).routes
                   if getattr(r, "path", "") == "/v1/jethub/accounts"][0]
        return asyncio.run(handler(channel="buddy", credits=credits))

    def test_first_open_has_no_numbers(self):
        """从来没查过：回 null（画「—」），但绝不回 0。"""
        out = self._accounts(0)
        self.assertFalse(out["queried"])
        self.assertIsNone(out["accounts"][0]["credits"])
        self.assertEqual(out["accounts"][0]["credits_source"], "")

    def test_second_open_shows_snapshot(self):
        """查过一次之后，再打开不用再打上游，直接给上次的数字 + 年龄。"""
        live = self._accounts(1)
        self.assertEqual(live["accounts"][0]["credits_source"], "live")
        self.assertAlmostEqual(live["accounts"][0]["available"], 640.5, places=2)

        before = len(self.host.calls)
        snap = self._accounts(0)
        # 这一轮不许再问上游积分
        asked = [m for m, _ in self.host.calls[before:]]
        self.assertNotIn("credits.balances", asked, "开页面又打了一次上游")

        row = snap["accounts"][0]
        self.assertEqual(row["credits_source"], "snapshot")
        self.assertAlmostEqual(row["credits"], 1000.0, places=2)
        self.assertAlmostEqual(row["available"], 640.5, places=2)
        self.assertEqual(row["package_count"], 1)
        self.assertIsNotNone(row["credits_age"])
        self.assertLess(row["credits_age"], 5)

    def test_snapshot_survives_restart(self):
        """快照落在 db 里，不是内存 —— 重开引擎也还在。"""
        self._accounts(1)
        raw = db.get_snapshot("buddy", "buddy-a")
        self.assertIsNotNone(raw)
        self.assertAlmostEqual(raw["available"], 640.5, places=2)
        self.assertAlmostEqual(raw["total_amt"], 1000.0, places=2)
        self.assertEqual(raw["pkg_count"], 1)

    def test_checkin_all_channels_is_concurrent(self):
        """两个渠道各睡 300ms：串行要 600ms+，并发应该接近 300ms。"""
        self.host.delay = 0.3

        async def fake_gather_core():
            return (["buddy", "opencode"],
                    {"buddy": {"accounts": {"total": 2}},
                     "opencode": {"accounts": {"total": 1}}},
                    {}, {}, {})

        rj._gather_core = fake_gather_core
        out = asyncio.run(self._checkin({}))
        self.assertTrue(out["ok"])
        self.assertEqual(out["state"], "done")
        self.assertEqual(len(out["results"]), 2)
        self.assertLess(out["elapsed_ms"], 550, f"渠道还是串行的：{out['elapsed_ms']}ms")

    def test_checkin_does_not_run_growth_tasks_by_default(self):
        """默认只签到。成长任务单账号 90–270s，默认开启就等于「签到永远很慢」。"""
        asyncio.run(self._checkin({"channel": "buddy"}))
        payloads = [p for m, p in self.host.calls if m == "credits.claimAll"]
        self.assertTrue(payloads)
        self.assertIs(payloads[-1].get("runTasks"), False)
        self.assertNotIn("budgetMs", payloads[-1])

    def test_grow_mode_carries_budget(self):
        """显式要成长积分时：runTasks=True 且必须带预算，否则一轮能跑十几分钟。"""
        asyncio.run(self._checkin({"channel": "buddy", "grow": True}))
        payload = [p for m, p in self.host.calls if m == "credits.claimAll"][-1]
        self.assertIs(payload.get("runTasks"), True)
        self.assertGreater(int(payload.get("budgetMs") or 0), 0)

    def test_checkin_job_is_pollable(self):
        """任务要能在 HTTP 层被查到，并且不存在时报 404（引擎重启过的情况）。"""
        out = asyncio.run(self._checkin({"channel": "buddy"}))
        status = asyncio.run(self._status(out["job_id"]))
        self.assertEqual(status["state"], "done")
        self.assertEqual(status["mode"], "claim")
        with self.assertRaises(HTTPException) as ctx:
            asyncio.run(self._status("ck-does-not-exist"))
        self.assertEqual(ctx.exception.status_code, 404)

    def test_settlement_does_not_clobber_total(self):
        """差分结算只报 remaining，不能把「总额 / 包数」顺手写成可用值。

        这一幕真的会发生：任务结束时后台结算写一次快照（只知道 available），
        如果它把 total_amt 也覆盖成 available，界面上「总额 1100」会突然变成 640。
        """
        db.put_snapshot("buddy", "acc-x", "空", 640.0, 100.0, total_amt=1000.0, pkg_count=2)
        db.put_snapshot("buddy", "acc-x", "空", 600.0, 140.0)      # 结算路径：不知道总量
        row = db.get_snapshot("buddy", "acc-x")
        self.assertAlmostEqual(row["available"], 600.0, places=2)
        self.assertAlmostEqual(row["total_amt"], 1000.0, places=2)
        self.assertEqual(row["pkg_count"], 2)

    def _route(self, path: str):
        return [r.endpoint for r in rj.create_router(lambda: None).routes
                if getattr(r, "path", "") == path][0]

    async def _checkin(self, body: dict) -> dict:
        """发起签到并把后台任务跑完，返回最终状态（等价于前端轮询到 done）。

        三个步骤必须在**同一条事件循环**里：job 的后台 task 是 loop 里创建的，
        `asyncio.run` 退出时那条 loop 就关了，task 会被直接取消。
        """
        req = rj.CheckinBody(**body)
        started = await self._route("/v1/jethub/checkin")(req)
        job_id = started.get("job_id") or ""
        self.assertTrue(job_id, f"没拿到 job_id：{started}")
        task = rj._CHECKIN_JOBS[job_id].get("task")
        if task is not None:
            await task
        return await self._status(job_id)

    async def _status(self, job_id: str) -> dict:
        return await self._route("/v1/jethub/checkin/{job_id}")(job_id)

    def test_login_for_static_key_channel_is_rejected_early(self):
        """opencode 用静态 Key：在引擎这一层就说清楚，别让宿主回 unknown provider。"""
        handler = [r for r in rj.create_router(lambda: None).routes
                   if getattr(r, "path", "") == "/v1/jethub/account/create"][0].endpoint
        with self.assertRaises(HTTPException) as ctx:
            asyncio.run(handler(rj.CreateBody(channel="opencode")))
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertIn("不支持浏览器登录", str(ctx.exception.detail))
        self.assertIn("API Key", str(ctx.exception.detail))
        # 根本没打到宿主
        self.assertNotIn("account.create", [m for m, _ in self.host.calls])

    def test_channel_rows_expose_login_supported(self):
        rows = [rj._channel_row("opencode", {}), rj._channel_row("buddy", {})]
        self.assertFalse(rows[0]["login_supported"])
        self.assertTrue(rows[1]["login_supported"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
