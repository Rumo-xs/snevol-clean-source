"""OpenCode 直连适配器。

最简单的一家：一个静态 `api_key` + 标准 OpenAI 兼容端点，没有 OAuth、没有指纹。
它在 JetHub 里也基本是"透传"，所以这是验证"直连链路"的第一个样本 ——
只要它通了，说明凭据读取、请求发送、SSE 解析这三段都对。
"""

from __future__ import annotations

import uuid
from collections.abc import AsyncIterator
from typing import Any

from .base import VendorAdapter, VendorError, classify, client, sse_events

BASE = "https://opencode.ai/zen/go/v1"
# opencode 网关要求带会话头，否则 400 MissingSessionID（不是鉴权，是路由提示）
_SESSION = f"snevol-{uuid.uuid4().hex}"


def _headers(cred) -> dict[str, str]:
    return {
        "Authorization": f"Bearer {cred.get('api_key') or ''}",
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
        "x-opencode-session": _SESSION,
    }


class OpenCodeAdapter(VendorAdapter):
    id = "opencode"
    label = "OpenCode"

    async def models(self, cred) -> list[dict[str, Any]]:
        resp = await client().get(f"{BASE}/models", headers=_headers(cred))
        if resp.status_code >= 400:
            raise VendorError(f"opencode models HTTP {resp.status_code}",
                              kind=classify(resp.status_code, resp.text[:400]),
                              status=resp.status_code, vendor=self.id)
        doc = resp.json() if resp.text else {}
        out: list[dict[str, Any]] = []
        for item in (doc.get("data") or []):
            if not isinstance(item, dict):
                continue
            mid = str(item.get("id") or "")
            if not mid:
                continue
            low = mid.lower()
            caps = ["chat", "json", "tools"]
            if any(h in low for h in ("glm", "kimi", "deepseek", "qwen", "claude", "gpt")):
                caps.append("long_form")
            out.append({
                "id": f"opencode/{mid}",
                "api_id": mid,
                "label": str(item.get("name") or mid),
                "ctx_in": int(item.get("context_length") or 262144),
                "ctx_out": int(item.get("max_output_tokens") or 32768),
                "caps": caps,
                "price": {"input": 0.0, "output": 0.0, "cached_input": 0.0},
                "quality": {"long_form": 3, "prose": 3, "json": 4, "planning": 3},
            })
        return out

    async def stream(self, cred, model: str, messages: list[dict[str, Any]],
                     **opts: Any) -> AsyncIterator[dict[str, Any]]:
        api_id = model.split("/", 1)[1] if "/" in model else model
        payload: dict[str, Any] = {"model": api_id, "messages": messages, "stream": True}
        for key in ("max_tokens", "temperature", "stop", "reasoning_effort"):
            if opts.get(key) is not None:
                payload[key] = opts[key]
        payload["stream_options"] = {"include_usage": True}

        resp = await client().post(f"{BASE}/chat/completions", json=payload,
                                   headers=_headers(cred))
        if resp.status_code >= 400:
            text = (await resp.aread()).decode("utf-8", "replace")[:600]
            raise VendorError(f"opencode HTTP {resp.status_code}: {text[:200]}",
                              kind=classify(resp.status_code, text),
                              status=resp.status_code, vendor=self.id)

        finish = ""
        async for chunk in sse_events(resp):
            if err := chunk.get("error"):
                msg = err.get("message") if isinstance(err, dict) else str(err)
                raise VendorError(f"opencode: {msg}", kind=classify(400, str(msg)),
                                  vendor=self.id)
            usage = chunk.get("usage")
            if isinstance(usage, dict):
                yield {"type": "usage",
                       "input_tokens": int(usage.get("prompt_tokens") or 0),
                       "output_tokens": int(usage.get("completion_tokens") or 0),
                       "cached_tokens": int((usage.get("prompt_tokens_details") or {})
                                            .get("cached_tokens") or 0)}
            for choice in chunk.get("choices") or []:
                delta = choice.get("delta") or {}
                if piece := (delta.get("reasoning_content") or delta.get("reasoning")):
                    yield {"type": "reasoning", "text": piece}
                if piece := delta.get("content"):
                    yield {"type": "delta", "text": piece}
                if fr := choice.get("finish_reason"):
                    finish = fr
        yield {"type": "done", "finish": finish or "stop"}
