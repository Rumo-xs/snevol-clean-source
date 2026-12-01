"""厂商直连模块的离线契约测试：归一化、错误分类、凭据解析。

为什么这些能测：它们都是纯函数 / 纯读盘，不需要真凭据、不打外网。
真正的"发请求"必须等 JetHub 登录过一次才能验（账号已清空），
那部分靠在设置 › JetHub 里点「探测」来验证，不写成会飘的联网单测。
"""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "engine"))

from snevol.llm.vendors import base, codebuddy, trae  # noqa: E402
from snevol.llm.vendors import creds as vendor_creds  # noqa: E402


class CodeBuddyBodyTest(unittest.TestCase):
    def test_forces_stream(self):
        body = codebuddy.prepare_body({"model": "hy3", "messages": [], "stream": False})
        self.assertTrue(body["stream"])

    def test_developer_role_becomes_system(self):
        body = codebuddy.prepare_body({
            "messages": [{"role": "developer", "content": "x"},
                         {"role": "user", "content": "y"}],
        })
        self.assertEqual([m["role"] for m in body["messages"]], ["system", "user"])

    def test_nested_reasoning_dropped_but_flat_effort_kept(self):
        body = codebuddy.prepare_body({
            "messages": [], "reasoning": {"effort": "high"}, "reasoning_effort": "low",
        })
        self.assertNotIn("reasoning", body)
        self.assertEqual(body["reasoning_effort"], "low")

    def test_stream_options_removed(self):
        body = codebuddy.prepare_body({"messages": [], "stream_options": {"include_usage": True}})
        self.assertNotIn("stream_options", body)

    def test_tool_choice_object_flattened(self):
        body = codebuddy.prepare_body({
            "messages": [],
            "tool_choice": {"type": "function", "function": {"name": "read_chapter"}},
        })
        self.assertEqual(body["tool_choice"], "read_chapter")

    def test_tool_choice_none_drops_tools(self):
        body = codebuddy.prepare_body({
            "messages": [], "tool_choice": "none", "tools": [{"x": 1}],
        })
        self.assertNotIn("tool_choice", body)
        self.assertNotIn("tools", body)


class ClassifyTest(unittest.TestCase):
    def test_payment(self):
        self.assertEqual(base.classify(402, ""), "hard_credit")

    def test_chinese_credit_marker(self):
        self.assertEqual(base.classify(400, "积分不足"), "hard_credit")

    def test_session_dead(self):
        self.assertEqual(base.classify(400, '{"code":11128,"msg":"unapproved channel"}'),
                         "session_dead")

    def test_rate_and_server(self):
        self.assertEqual(base.classify(429, ""), "rate")
        self.assertEqual(base.classify(503, ""), "server")
        self.assertTrue(base.VendorError("x", kind="server").retryable)
        self.assertFalse(base.VendorError("x", kind="session_dead").retryable)


class CredentialsTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = Path(self.dir.name) / "credentials.yaml"
        self.path.write_text(
            "version: 1\n"
            "refs:\n"
            "  BUDDY_ACCOUNT_AAA: '{\"access_token\":\"t1\",\"domain\":\"www.codebuddy.cn\","
            "\"expires_at\":9999999999999}'\n"
            "  BUDDY_ACCOUNT_OLD: '{\"access_token\":\"t0\",\"expires_at\":1000}'\n"
            "  OPENCODE_ANON_1: '{\"api_key\":\"public\"}'\n"
            "  PLAIN_KEY: sk-plain\n"
            "records:\n"
            "  client-connection/browser-session:\n"
            "    kind: grant\n",
            encoding="utf-8",
        )
        self._old = vendor_creds._cache.copy()

    def tearDown(self):
        vendor_creds._cache.clear()
        vendor_creds._cache.update(self._old)
        self.dir.cleanup()

    def _load(self):
        vendor_creds._cache.update(path="", mtime=0.0, refs={})
        vendor_creds.credentials_path = lambda: self.path  # type: ignore[assignment]
        return vendor_creds._refs()

    def test_refs_parsed_and_records_ignored(self):
        refs = self._load()
        self.assertIn("BUDDY_ACCOUNT_AAA", refs)
        self.assertIn("PLAIN_KEY", refs)
        self.assertNotIn("client-connection/browser-session", refs)

    def test_accounts_grouped_by_vendor(self):
        self._load()
        self.assertEqual([c.ref for c in vendor_creds.accounts("codebuddy")],
                         ["BUDDY_ACCOUNT_AAA", "BUDDY_ACCOUNT_OLD"])
        self.assertEqual([c.ref for c in vendor_creds.accounts("opencode")],
                         ["OPENCODE_ANON_1"])

    def test_first_usable_skips_expired(self):
        self._load()
        cred = vendor_creds.first_usable("codebuddy")
        self.assertIsNotNone(cred)
        self.assertEqual(cred.ref, "BUDDY_ACCOUNT_AAA")
        self.assertEqual(cred.get("domain"), "www.codebuddy.cn")


class TraeSoloTest(unittest.TestCase):
    def test_body_is_solo_shaped(self):
        body = trae.solo_body("DeepSeek-V4-Pro", [{"role": "user", "content": "hi"}],
                              max_tokens=128)
        self.assertTrue(body["stream"])
        self.assertEqual(body["function"], "solo_work_lite")
        self.assertEqual(body["config_name"], "DeepSeek-V4-Pro")
        self.assertEqual(body["model"], "DeepSeek-V4-Pro")
        self.assertEqual(body["messages"][0]["content"], [{"type": "text", "text": "hi"}])

    def test_model_with_variant_suffix_uses_base_config(self):
        body = trae.solo_body("glm-5__max", [])
        self.assertEqual(body["config_name"], "glm-5")

    def test_headers_carry_three_tokens_and_device(self):
        cred = vendor_creds.Credential(
            ref="TRAE_ACCOUNT_X", raw="", mtime=0.0,
            payload={"access_token": "tok", "uid": "u1", "machine_id": "m1", "device_id": "d1"},
        )
        headers = trae.solo_headers(cred)
        self.assertEqual(headers["Authorization"], "Cloud-IDE-JWT tok")
        self.assertEqual(headers["X-Cloudide-Token"], "tok")
        self.assertEqual(headers["X-Ide-Token"], "tok")
        self.assertEqual(headers["X-Uid"], "u1")
        self.assertEqual(headers["X-Machine-Id"], "m1")
        self.assertEqual(headers["X-Device-Id"], "d1")

    def test_headers_omit_device_when_absent(self):
        cred = vendor_creds.Credential(
            ref="TRAE_ACCOUNT_Y", raw="", mtime=0.0, payload={"access_token": "tok", "uid": "u"},
        )
        headers = trae.solo_headers(cred)
        self.assertNotIn("X-Machine-Id", headers)
        self.assertNotIn("X-Device-Id", headers)

    def test_parse_output_event(self):
        ev = trae.parse_solo_event("output", '{"response":"你","reasoning_content":"想"}')
        self.assertEqual(ev, {"type": "chunk", "text": "你", "reasoning": "想"})

    def test_parse_usage_done_error(self):
        self.assertEqual(trae.parse_solo_event("token_usage", '{"prompt_tokens":3,"completion_tokens":9}'),
                         {"type": "usage", "input_tokens": 3, "output_tokens": 9})
        self.assertEqual(trae.parse_solo_event("done", '{"finish_reason":"length"}'),
                         {"type": "done", "finish": "length"})
        err = trae.parse_solo_event("error", '{"code":4008,"message":"quota exceeded"}')
        self.assertEqual(err["type"], "error")
        self.assertIn("quota", err["message"])

    def test_unknown_event_ignored_and_bad_json_safe(self):
        self.assertIsNone(trae.parse_solo_event("heartbeat", "{}"))
        self.assertIsNone(trae.parse_solo_event("output", "not json"))


if __name__ == "__main__":
    unittest.main()
