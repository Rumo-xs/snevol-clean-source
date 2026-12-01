"""Anthropic Messages API 适配器。

与 OpenAI 的差异：system 是顶层字段；content 是 block 数组；
SSE 用 event 名区分类型；max_tokens 必填。
"""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from ..registry import ModelSpec, ProviderSpec
from ..types import CompletionRequest, LLMError, StreamEvent, Usage

_TIMEOUT = httpx.Timeout(connect=20.0, read=600.0, write=60.0, pool=20.0)
_API_VERSION = "2023-06-01"


def _headers(api_key: str) -> dict[str, str]:
    return {
        "x-api-key": api_key,
        "anthropic-version": _API_VERSION,
        "content-type": "application/json",
        "accept": "text/event-stream",
    }


def _payload(model: ModelSpec, req: CompletionRequest) -> dict[str, Any]:
    return {
        "model": model.api_model,
        "max_tokens": req.max_tokens or min(model.ctx_out, 8192),
        "stream": True,
        "messages": [{"role": m.role.value, "content": m.content} for m in req.messages],
        **({"system": req.system} if req.system else {}),
        **({"temperature": req.temperature} if req.temperature is not None else {}),
        **({"stop_sequences": req.stop} if req.stop else {}),
    }


async def stream(
    spec: ProviderSpec, model: ModelSpec, req: CompletionRequest, api_key: str
) -> AsyncIterator[StreamEvent]:
    url = spec.base_url.rstrip("/") + "/messages"
    usage = Usage()
    finish = ""

    try:
        async with httpx.AsyncClient(timeout=_TIMEOUT) as client:
            async with client.stream("POST", url, json=_payload(model, req),
                                     headers=_headers(api_key)) as resp:
                if resp.status_code >= 400:
                    body = (await resp.aread()).decode("utf-8", "replace")[:600]
                    raise LLMError(
                        f"{spec.id}/{model.id} HTTP {resp.status_code}: {body}",
                        code={401: "auth", 429: "rate_limit"}.get(resp.status_code, "http_error"),
                        retryable=resp.status_code in (429, 529) or resp.status_code >= 500,
                        status=resp.status_code, provider=spec.id, model=model.id,
                    )

                async for line in resp.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    try:
                        evt = json.loads(line[5:].strip())
                    except json.JSONDecodeError:
                        continue

                    etype = evt.get("type")
                    if etype == "content_block_delta":
                        delta = evt.get("delta") or {}
                        if text := delta.get("text"):
                            yield StreamEvent(type="delta", text=text,
                                              provider=spec.id, model=model.id)
                        elif thinking := delta.get("thinking"):
                            yield StreamEvent(type="reasoning", text=thinking,
                                              provider=spec.id, model=model.id)
                    elif etype == "message_start":
                        u = (evt.get("message") or {}).get("usage") or {}
                        usage.input_tokens = u.get("input_tokens", 0)
                        usage.cached_tokens = u.get("cache_read_input_tokens", 0)
                    elif etype == "message_delta":
                        finish = (evt.get("delta") or {}).get("stop_reason") or finish
                        u = evt.get("usage") or {}
                        if u.get("output_tokens"):
                            usage.output_tokens = u["output_tokens"]
                    elif etype == "error":
                        err = evt.get("error") or {}
                        raise LLMError(f"{spec.id}: {err.get('message', 'error')}",
                                       code="upstream", retryable=True,
                                       provider=spec.id, model=model.id)
    except LLMError:
        raise
    except httpx.HTTPError as exc:
        raise LLMError(f"{spec.id}/{model.id} 连接失败: {exc}", code="network",
                       retryable=True, provider=spec.id, model=model.id) from exc

    p = model.price
    usage.cost_usd = round(
        max(usage.input_tokens - usage.cached_tokens, 0) / 1e6 * p.input
        + usage.cached_tokens / 1e6 * (p.cached_input or p.input)
        + usage.output_tokens / 1e6 * p.output, 6,
    )
    if usage.input_tokens or usage.output_tokens:
        yield StreamEvent(type="usage", usage=usage, provider=spec.id, model=model.id)
    yield StreamEvent(type="done", finish=finish or "stop", provider=spec.id, model=model.id)


async def probe(spec: ProviderSpec, model: ModelSpec, api_key: str) -> dict[str, Any]:
    payload = {
        "model": model.api_model,
        "max_tokens": 1,
        "messages": [{"role": "user", "content": "ping"}],
    }
    try:
        async with httpx.AsyncClient(timeout=httpx.Timeout(30.0)) as client:
            resp = await client.post(spec.base_url.rstrip("/") + "/messages",
                                     json=payload, headers=_headers(api_key))
            if resp.status_code >= 400:
                return {"ok": False, "code": f"http_{resp.status_code}",
                        "message": resp.text[:300]}
            return {"ok": True, "latency_ms": int(resp.elapsed.total_seconds() * 1000)}
    except httpx.HTTPError as exc:
        return {"ok": False, "code": "network", "message": str(exc)[:300]}
