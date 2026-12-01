"""厂商要求的额外请求头。

opencode 网关不带 `x-opencode-session` 就 400：
    {"type":"MissingSessionID","message":"Request is missing x-opencode-session
     and cannot be routed efficiently"}
它不是鉴权，是路由提示。这条测试钉住"只有 opencode 才加"，别浇到别人头上。
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
os.environ.setdefault("SNEVOL_HOME", tempfile.mkdtemp(prefix="snevol-hdr-"))
sys.path.insert(0, str(ROOT / "engine"))

from snevol.llm.protocols.openai_compat import _headers  # noqa: E402
from snevol.llm.registry import ModelSpec, ProviderSpec  # noqa: E402


def _model() -> ModelSpec:
    return ModelSpec(id="m", api_id="m")


class HeaderTest(unittest.TestCase):
    def test_opencode_网关自动补会话头(self):
        spec = ProviderSpec(id="opencode", base_url="https://opencode.ai/zen/go/v1")
        h = _headers(spec, "k")
        self.assertIn("x-opencode-session", h)
        self.assertTrue(h["x-opencode-session"])

    def test_其它厂商不补(self):
        for url in ("https://api.jethub.cn/v1", "https://api.deepseek.com/v1"):
            h = _headers(ProviderSpec(id="x", base_url=url), "k")
            self.assertNotIn("x-opencode-session", h, f"{url} 不该带 opencode 的头")

    def test_配置里写死的头照发(self):
        spec = ProviderSpec(
            id="x",
            base_url="https://api.example.com/v1",
            quirks={"headers": {"x-tenant": "abc"}},
        )
        self.assertEqual(_headers(spec, "k")["x-tenant"], "abc")

    def test_配置里显式给了会话头就以配置为准(self):
        spec = ProviderSpec(
            id="opencode",
            base_url="https://opencode.ai/zen/go/v1",
            quirks={"headers": {"x-opencode-session": "mine"}},
        )
        self.assertEqual(_headers(spec, "k")["x-opencode-session"], "mine")

    def test_api_id_把本地名和上游名解耦(self):
        """网关要求 provider/model 形式，本地标识不必跟着改。

        jethub 这类网关要 `jet/trae/glm-5.3`，但界面上显示长串很难认 ——
        ModelSpec.api_id 就是干这个的，配置漏填就会 400
        "model must use provider/model format"。
        """
        from snevol.llm.registry import ModelSpec

        self.assertEqual(ModelSpec(id="trae-glm-5.3", api_id="jet/trae/glm-5.3").api_model,
                         "jet/trae/glm-5.3")
        # 留空就退回 id
        self.assertEqual(ModelSpec(id="gpt-x").api_model, "gpt-x")

    def test_opencode_不发_temperature(self):
        """kimi-k3.1-pro 只接受 temperature=1，别的值直接 400。

        opencode 背后 38 个上游模型规矩各不相同，逐个试探不现实 ——
        网关层统一不发，用上游默认值。
        """
        from snevol.llm.protocols.openai_compat import _build_payload
        from snevol.llm.types import CompletionRequest, Message

        req = CompletionRequest(messages=[Message.user("hi")], temperature=0.85)

        oc = ProviderSpec(id="opencode", base_url="https://opencode.ai/zen/go/v1")
        self.assertNotIn("temperature", _build_payload(oc, _model(), req))

        other = ProviderSpec(id="x", base_url="https://api.example.com/v1")
        self.assertEqual(_build_payload(other, _model(), req)["temperature"], 0.85)

    def test_配置可以让任何厂商不发_temperature(self):
        from snevol.llm.protocols.openai_compat import _build_payload
        from snevol.llm.types import CompletionRequest, Message

        spec = ProviderSpec(id="x", base_url="https://api.example.com/v1",
                            quirks={"no_temperature": True})
        req = CompletionRequest(messages=[Message.user("hi")], temperature=0.3)
        self.assertNotIn("temperature", _build_payload(spec, _model(), req))

    def test_不填密钥时不带鉴权头(self):
        h = _headers(ProviderSpec(id="x", base_url="https://a/b"), "")
        self.assertNotIn("authorization", {k.lower() for k in h})


if __name__ == "__main__":
    unittest.main()
