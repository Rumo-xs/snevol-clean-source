"""记账链路：一次 Agent 调用 → 用量行 → 会话 run_id → 积分账单。

这条链上任何一环断了，界面上的结果都是一样的——「不显示积分」：
- jethub 网关的渠道藏在**模型名**里（`buddy/xxx`），厂商 quirks 没有 channel
- Agent 走 openai_compat 而不是 llm.router，之前压根不结算
- `_LAST_RUN_ID` 从没被赋值，会话里的 run_id 一直是 0，`/credits/run/0` 查不到东西

所以这里用「假模型 + 假余额」把三段串起来验，不依赖真上游、不烧 token。
"""

from __future__ import annotations

import asyncio
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-acc-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.agent import runner  # noqa: E402
from snevol.llm import credits  # noqa: E402
from snevol.llm.types import Message  # noqa: E402
from snevol.project import chat, store  # noqa: E402
from snevol.store import db  # noqa: E402


def _spec(model_id: str = "trae/seed-2") -> SimpleNamespace:
    return SimpleNamespace(
        id="jethub",
        quirks={"stream_usage": True},
        protocol="openai",
        base_url="http://127.0.0.1:1/v1",
        models=[SimpleNamespace(id=model_id, api_model=model_id, caps=["chat", "tools"],
                                ctx_in=128000, ctx_out=8192,
                                price=SimpleNamespace(input=0, output=0, cached_input=0))],
    )


class ChannelResolutionTest(unittest.TestCase):
    def test_jethub_channel_comes_from_model_id(self):
        spec = _spec("trae/seed-2")
        model = spec.models[0]
        self.assertEqual(credits.channel_of(spec, model), "trae")

    def test_jethub_model_without_slash_is_not_billed(self):
        """`aggregate` 这类没有渠道前缀的模型不该被算成某个渠道。"""
        spec = _spec("noslash")
        self.assertEqual(credits.channel_of(spec, spec.models[0]), "")

    def test_vendor_quirk_still_wins(self):
        spec = SimpleNamespace(id="codebuddy", quirks={"vendor": "codebuddy"})
        model = SimpleNamespace(id="hy3", api_model="hy3")
        # 直连厂商带 vendor 声明：codebuddy 对应 JetHub 的 buddy 渠道
        self.assertEqual(credits.channel_of(spec, model), "buddy")


class AgentAccountingTest(unittest.TestCase):
    def setUp(self) -> None:
        db.connect()
        self.pid = store.create("记账书", "").id
        self._orig = (runner._resolve_model, runner._TURN_CTX.copy(), runner._LAST_RUN_ID)
        spec = _spec()
        model = spec.models[0]

        async def fake_stream_call(*_a, **_kw):
            # 故意睡一下：验证 duration_ms 真的在测这一次调用，而不是恒为 0
            await asyncio.sleep(0.02)
            yield {"type": "delta", "text": "好"}
            yield {"type": "done", "response": {
                "content": "好，已经看过了。",
                "tool_calls": [],
                "usage": {"input_tokens": 1200, "output_tokens": 30, "cached_tokens": 800},
                "finish": "stop",
            }}

        self._fake_call = fake_stream_call
        runner._resolve_model = lambda _ref: (spec, model, "fake-key")

        # 基线：本轮开始前「累计已用 100」。差分记账全靠它。
        db.put_snapshot("trae", "trae-a", "空", 900.0, 100.0, total_amt=1000.0, pkg_count=1)
        # 结算时读到的「现在」：used 130 → 本轮消耗 30
        self._balances = [
            [{"account_id": "trae-a", "nickname": "空", "available": 870.0, "used_total": 130.0}],
        ]
        self._orig_balances = credits._read_balances
        credits._read_balances = lambda channel: self._balances.pop(0) if self._balances else []

    def tearDown(self) -> None:
        runner._resolve_model, ctx, run_id = self._orig
        runner._TURN_CTX.clear()
        runner._TURN_CTX.update(ctx)
        runner._LAST_RUN_ID = run_id
        credits._read_balances = self._orig_balances
        import shutil

        shutil.rmtree(store.PROJECTS_DIR / self.pid, ignore_errors=True)

    def _run_turn(self) -> list[dict]:
        import snevol.agent.tools as tools_mod

        orig_call = tools_mod.registry if hasattr(tools_mod, "registry") else None
        from snevol.llm.protocols import openai_compat

        orig = openai_compat.stream_call
        openai_compat.stream_call = self._fake_call
        try:
            async def go():
                return [ev async for ev in runner.run(self.pid, "看看项目", "jethub/buddy/x")]
            return asyncio.run(go())
        finally:
            openai_compat.stream_call = orig

    def test_turn_binds_run_id_and_ledger(self):
        events = self._run_turn()
        kinds = [e.get("type") for e in events]
        self.assertIn("final", kinds, f"没跑出 final：{kinds}")

        # 1. 用量行：有 project_id、有耗时
        rows = db.recent_runs(limit=5)
        mine = [r for r in rows if r["task"] == "agent"]
        self.assertTrue(mine, "没有记下用量")
        row = mine[0]
        self.assertEqual(row["project_id"], self.pid)
        self.assertGreater(row["input_tokens"], 0)
        self.assertGreater(row["duration_ms"], 0, "duration_ms 还是 0")

        # 2. 会话里这一轮要带上 run_id（界面查积分全靠它）
        turn = chat.load(self.pid).turns[-1]
        self.assertGreater(turn.run_id, 0, f"run_id 没绑上：{turn.run_id}")

        # 3. 后台结算：轮询到账单落库
        deadline = time.time() + 8
        entry = None
        while time.time() < deadline:
            entry = db.run_credits(turn.run_id)
            if entry is not None:
                break
            time.sleep(0.05)
        self.assertIsNotNone(entry, "积分账单没落库")
        self.assertAlmostEqual(entry["used"], 30.0, places=2)
        self.assertEqual(entry["channel"], "trae")

        # 4. 读会话时补账：界面上才会显示「积分 −30」
        data = chat.to_dict(self.pid)
        self.assertAlmostEqual(data["turns"][-1]["credits_used"], 30.0, places=2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
