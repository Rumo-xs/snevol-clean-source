"""请求载荷契约：推理强度只在显式给值时出现，默认请求必须和以前一模一样。"""

from __future__ import annotations

import asyncio
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "engine"))

from snevol.llm.protocols import openai_compat  # noqa: E402

CAPTURED: dict = {}


class _Resp:
    status_code = 200

    def json(self):
        return {
            "choices": [{"message": {"content": "ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 3, "completion_tokens": 2},
        }


class _Client:
    def __init__(self, *args, **kwargs):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        return False

    async def post(self, url, json=None, headers=None):
        CAPTURED.clear()
        CAPTURED.update(json or {})
        return _Resp()


def _spec():
    return SimpleNamespace(
        id="fake",
        base_url="https://example.invalid/v1",
        quirks={},
        auth=SimpleNamespace(type="bearer", header="authorization", prefix="Bearer "),
    )


def _model():
    return SimpleNamespace(
        id="m1", api_model="m1", ctx_out=8192,
        price=SimpleNamespace(input=1.0, output=2.0, cached_input=0.5),
    )


class PayloadTest(unittest.TestCase):
    def setUp(self):
        self._orig = openai_compat.httpx.AsyncClient
        openai_compat.httpx.AsyncClient = _Client

    def tearDown(self):
        openai_compat.httpx.AsyncClient = self._orig

    def _call(self, **kwargs):
        return asyncio.run(openai_compat.call(
            _spec(), _model(), [{"role": "user", "content": "hi"}], "k", **kwargs
        ))

    def test_no_effort_by_default(self):
        self._call()
        self.assertNotIn("reasoning_effort", CAPTURED)
        self.assertEqual(CAPTURED["model"], "m1")

    def test_effort_included_when_given(self):
        self._call(reasoning_effort="high")
        self.assertEqual(CAPTURED["reasoning_effort"], "high")

    def test_result_passthrough(self):
        out = self._call()
        self.assertEqual(out["content"], "ok")
        self.assertEqual(out["usage"]["input_tokens"], 3)


if __name__ == "__main__":
    unittest.main(verbosity=2)
