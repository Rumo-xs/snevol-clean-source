"""Google Gemini generateContent 适配器（SSE 流式）。

差异：角色是 user/model（没有 assistant）；system 走 systemInstruction；
密钥走 query param；流式用 alt=sse。
"""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from typing import Any

import httpx

from ..registry import ModelSpec, ProviderSpec
from ..types import CompletionRequest, LLMError, StreamEvent, Usage

_TIMEOUT = httpx.Timeout(connect=20.0, read=600.0, write=60.0, pool=20.0)


def _payload(req: CompletionRequest) -> dict[str, Any]:
    contents = [
        {"role": "model" if m.role.value == "assistant" else "user",
         "parts": [{"text": m.content}]}
        for m in req.messages if m.role.value != "system"
    ]
    gen: dict[str, Any] = {}
    if req.max_tokens:
        gen["maxOutputTokens"] = req.max_tokens
    if req.temperature is not None:
        gen["temperature"] = req.temperature
    if req.stop:
        gen["stopSequences"] = req.stop
    if req.json_mode:
        gen["responseMimeType"] = "application/json"

    body: dict[str, Any] = {"contents": contents}
    if req.system:
        body["systemInstruction"] = {"parts": [{"text": req.system}]}
    if gen:
        body["generationConfig"] = gen
    return body


async def stream(
    spec: ProviderSpec, model: ModelSpec, req: CompletionRequest, api_key: str
) -> AsyncIterator[StreamEvent]:
    base = spec.base_url.rstrip("/")
    url = f"{base}/models/{model.api_model}:streamGenerateContent"
    params = {"alt": "sse", "key": api_key}
    usage = Usage()
    finish = ""

    try:
        async with httpx.AsyncClient(timeout=_TIMEOUT) as client:
            async with client.stream("POST", url, params=params,
                                     json=_payload(req),
                                     headers={"content-type": "application/json"}) as resp:
                if resp.status_code >= 400:
                    body = (await resp.aread()).decode("utf-8", "replace")[:600]
                    raise LLMError(
                        f"{spec.id}/{model.id} HTTP {resp.status_code}: {body}",
                        code={400: "bad_request", 403: "auth", 429: "rate_limit"}.get(
                            resp.status_code, "http_error"),
                        retryable=resp.status_code in (429,) or resp.status_code >= 500,
                        status=resp.status_code, provider=spec.id, model=model.id,
                    )

                async for line in resp.aiter_lines():
                    if not line.startswith("data:"):
                        continue
                    try:
                        chunk = json.loads(line[5:].strip())
                    except json.JSONDecodeError:
                        continue

                    for cand in chunk.get("candidates") or []:
                        for part in (cand.get("content") or {}).get("parts") or []:
                            if text := part.get("text"):
                                yield StreamEvent(type="delta", text=text,
                                                  provider=spec.id, model=model.id)
                        if fr := cand.get("finishReason"):
                            finish = fr
                    if meta := chunk.get("usageMetadata"):
                        usage.input_tokens = meta.get("promptTokenCount", 0)
                        usage.output_tokens = meta.get("candidatesTokenCount", 0)
                        usage.cached_tokens = meta.get("cachedContentTokenCount", 0)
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
    url = f"{spec.base_url.rstrip('/')}/models/{model.api_model}:generateContent"
    payload = {"contents": [{"role": "user", "parts": [{"text": "ping"}]}],
               "generationConfig": {"maxOutputTokens": 1}}
    try:
        async with httpx.AsyncClient(timeout=httpx.Timeout(30.0)) as client:
            resp = await client.post(url, params={"key": api_key}, json=payload)
            if resp.status_code >= 400:
                return {"ok": False, "code": f"http_{resp.status_code}",
                        "message": resp.text[:300]}
            return {"ok": True, "latency_ms": int(resp.elapsed.total_seconds() * 1000)}
    except httpx.HTTPError as exc:
        return {"ok": False, "code": "network", "message": str(exc)[:300]}
