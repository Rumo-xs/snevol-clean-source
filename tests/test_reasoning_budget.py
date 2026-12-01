"""预算与路由契约：推理 token 和正文抢同一份 max_tokens，不能让正文被饿死。

背景（实测，不是推测）：`buddy/deepseek-v4-pro` 抽一章 4464 字正文的事实，
max_tokens=7000 时 —— 思维链吃掉整整 7000 token，正文 0 字，finish=length，
解析出 0 条事实，而且全程一声不响。去掉上限又会让它对着同一章想 5 分钟以上。
所以：①显式给的上限按「思维链 + 正文」留余量；②记账类任务换同族非推理模型。
"""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "engine"))

from snevol.llm import router  # noqa: E402
from snevol.llm.protocols import openai_compat  # noqa: E402
from snevol.llm.registry import ModelSpec, ProviderSpec  # noqa: E402
from snevol.llm.types import CompletionRequest  # noqa: E402
from snevol.project import facts  # noqa: E402


def _model(mid: str, *, reasoning: bool, price=(1.0, 2.0), ctx_out=100_000) -> ModelSpec:
    return ModelSpec(
        id=mid, api_model=mid, ctx_out=ctx_out,
        caps=["chat", "json"] + (["reasoning"] if reasoning else []),
        price={"input": price[0], "output": price[1]},
    )


class BudgetTest(unittest.TestCase):
    def test_explicit_budget_gets_headroom_for_chain(self):
        m = _model("m", reasoning=True, ctx_out=100_000)
        self.assertEqual(openai_compat._budget(m, 7000), 21000)

    def test_budget_clamped_to_ctx_out(self):
        m = _model("m", reasoning=True, ctx_out=10_000)
        self.assertEqual(openai_compat._budget(m, 7000), 10_000)

    def test_no_budget_means_full_ctx_out(self):
        m = _model("m", reasoning=True, ctx_out=65_536)
        self.assertEqual(openai_compat._budget(m, None), 65_536)

    def test_ctx_out_default_when_missing(self):
        m = _model("m", reasoning=False, ctx_out=0)
        self.assertEqual(openai_compat._budget(m, None), 8192)


class BookkeepingRoutingTest(unittest.TestCase):
    def setUp(self):
        self.spec = ProviderSpec(
            id="jet", protocol="openai", base_url="http://x/v1",
            models=[
                _model("buddy/deepseek-v4-pro", reasoning=True, price=(0.66, 1.98)),
                _model("buddy/deepseek-v4.1-flash", reasoning=False, price=(0.15, 0.6)),
                _model("buddy/glm-5.3", reasoning=True, price=(1.1, 3.9)),
                _model("qodercn-auto", reasoning=False, price=(0.0, 0.0)),
            ],
        )

    def _pick(self, task: str, mid="buddy/deepseek-v4-pro") -> str:
        req = CompletionRequest(messages=[], task=task)
        return router._light_for_bookkeeping(self.spec, self.spec.model(mid), req).id

    def test_bookkeeping_drops_to_same_family_light_model(self):
        for task in ("facts.extract", "state.extract", "chapter.digest", "chapter.review"):
            self.assertEqual(self._pick(task), "buddy/deepseek-v4.1-flash", task)

    def test_prose_tasks_keep_user_model(self):
        for task in ("chapter.draft", "rewrite.spans", "continue.write"):
            self.assertEqual(self._pick(task), "buddy/deepseek-v4-pro", task)

    def test_zero_price_endpoints_never_chosen(self):
        # qodercn-auto 单价 0，通常是没配好的空转端点，选它只会静默失败
        self.assertNotEqual(self._pick("facts.extract"), "qodercn-auto")

    def test_keeps_model_when_no_light_sibling(self):
        spec = ProviderSpec(
            id="solo", protocol="openai", base_url="http://x/v1",
            models=[_model("only/reasoner", reasoning=True)],
        )
        req = CompletionRequest(messages=[], task="facts.extract")
        self.assertEqual(
            router._light_for_bookkeeping(spec, spec.models[0], req).id, "only/reasoner"
        )


class FactsFailureVisibilityTest(unittest.TestCase):
    """空正文不能再变成「0 条事实，一切正常」。"""

    def setUp(self):
        self._orig = router.complete

    def tearDown(self):
        router.complete = self._orig

    def _extract(self, reply: str):
        async def fake(_req):
            return reply, None, "", ""
        router.complete = fake
        project = SimpleNamespace(chapter=lambda cid: SimpleNamespace(display="第一章"))
        return asyncio.run(facts.extract(project, "ch001", "正文" * 200))

    def test_empty_reply_sets_error(self):
        got = self._extract("")
        self.assertEqual(got, [])
        self.assertIn("空正文", facts.LAST_ERROR)

    def test_unparsable_reply_sets_error(self):
        # 有方括号但 JSON 坏了：模型在尝试按契约输出却写废了，必须报出来
        got = self._extract('[{key: 陈屿, value: 门卫}')
        self.assertEqual(got, [])
        self.assertIn("无法解析", facts.LAST_ERROR)

    def test_plain_prose_is_not_an_error(self):
        # 整章确实没有可抽的客观细节时，模型会直接说一句人话。
        # 这不算失败，不能报错，否则每章都要弹一次假警报。
        got = self._extract("这一章是纯心理描写，没有需要记录的具体细节。")
        self.assertEqual(got, [])
        self.assertEqual(facts.LAST_ERROR, "")

    def test_long_prose_without_array_is_flagged(self):
        got = self._extract("这章写得很细。" * 60)
        self.assertEqual(got, [])
        self.assertIn("没按 JSON", facts.LAST_ERROR)

    def test_good_reply_clears_error(self):
        payload = json.dumps([
            {"key": "陈屿.身份", "value": "设计事务所图纸设计人", "entity": "陈屿", "quote": "签名"}
        ], ensure_ascii=False)
        got = self._extract(payload)
        self.assertEqual(len(got), 1)
        self.assertEqual(got[0].key, "陈屿.身份")
        self.assertEqual(facts.LAST_ERROR, "")


class RewriteShapeTest(unittest.TestCase):
    """改写稿的两条硬约束：段首缩进不能丢，半截话不能混进来。"""

    def test_indent_restored(self):
        from snevol.writing import rewrite
        before = "　　早上七点零五，林知夏在办公室坐下。"
        # 模型把这俩全角空格吃了
        self.assertEqual(
            rewrite._restore_lead(before, "早上七点零五，林知夏在办公室坐下。"),
            "　　早上七点零五，林知夏在办公室坐下。",
        )
        # 本来就有缩进的不重复加
        self.assertEqual(
            rewrite._restore_lead(before, "　　早上七点零五，她坐下。"),
            "　　早上七点零五，她坐下。",
        )

    def test_cut_detection(self):
        from snevol.writing import rewrite
        before = "　　昨夜查完房她没回家，在值班室躺了三个钟头，梦里全是走廊的灯管在闪。"
        self.assertTrue(rewrite._looks_cut("　　昨夜查完房她没回家，在值班室躺了三个钟头，梦里", before))
        self.assertFalse(rewrite._looks_cut("　　昨夜查完房她没回家，睡了三小时。", before))
        self.assertFalse(rewrite._looks_cut("　　她没回家，在值班室躺了三个钟头。", before))


if __name__ == "__main__":
    unittest.main(verbosity=2)
