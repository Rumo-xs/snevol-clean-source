"""OpenAI 兼容协议适配器。

覆盖 OpenAI / DeepSeek / Moonshot / 智谱 / 通义 / SiliconFlow / OpenRouter /
Ollama / LM Studio 等所有兼容端点。差异全部由 quirks 收敛，不写厂商分支。
"""

from __future__ import annotations

import json
import uuid
from collections.abc import AsyncIterator
from typing import Any

import httpx

from ..registry import ModelSpec, ProviderSpec
from ..types import CompletionRequest, LLMError, StreamEvent, Usage

# 读超时给足：长篇单章可能连续输出数分钟
_TIMEOUT = httpx.Timeout(connect=20.0, read=600.0, write=60.0, pool=20.0)

# 显式给了 max_tokens 时的放大倍数。原因见 _budget()。
_BUDGET_FACTOR = 3


def _budget(model: ModelSpec, max_tokens: int | None) -> int:
    """把调用方给的 max_tokens 换成真正发给上游的上限。

    坑在这里：本机网关把思维链 token 也算进 max_tokens 里（OpenAI 官方不是这样）。
    实测 ds-v4-pro 抽一章事实：max_tokens=7000 → 思维链吃掉整整 7000 → 正文 0 字、
    finish=length、最后抽出 0 条事实；去掉上限又会让它对着 4 千字正文想五分钟。
    调用方填的 7000 本意是「正文最多 7000」，所以要按 思维链 + 正文 双份留余量。
    上限只是天花板不是目标，抬高不会让模型多写，只会让它别被截断在半路。
    """
    cap = model.ctx_out or 8192
    if not max_tokens:
        return cap
    return min(cap, max(max_tokens, max_tokens * _BUDGET_FACTOR))


def _build_payload(spec: ProviderSpec, model: ModelSpec, req: CompletionRequest) -> dict[str, Any]:
    quirks = spec.quirks
    messages: list[dict[str, str]] = []
    if req.system:
        messages.append({"role": "system", "content": req.system})
    messages.extend({"role": m.role.value, "content": m.content} for m in req.messages)

    payload: dict[str, Any] = {
        "model": model.api_model,
        "messages": messages,
        "stream": True,
    }

    max_field = quirks.get("max_tokens_field", "max_tokens")
    # 不要在这里压 8192：推理模型的思维链会独占输出预算。
    # 实测写一章：思维链 8706 字 + 正文 4480 字，8192 的上限会让正文直接出不来。
    # 上限交给 _budget()，它负责给思维链留出双份空间。
    payload[max_field] = _budget(model, req.max_tokens)

    if req.temperature is not None and not _no_temperature(spec):
        payload["temperature"] = req.temperature

    if req.json_mode:
        mode = quirks.get("json_mode", "native")
        if mode == "native":
            payload["response_format"] = {"type": "json_object"}
        elif mode == "schema" and quirks.get("json_schema"):
            payload["response_format"] = {
                "type": "json_schema",
                "json_schema": quirks["json_schema"],
            }
        # mode == "prompt" 时不动 payload，由提示词保证格式

    if quirks.get("stream_usage", True):
        payload["stream_options"] = {"include_usage": True}

    if req.stop:
        payload["stop"] = req.stop

    if req.reasoning_effort and not quirks.get("no_reasoning_effort"):
        payload["reasoning_effort"] = req.reasoning_effort

    for extra in quirks.get("extra_body", []) or []:
        payload.update(extra)
    return payload


def _no_temperature(spec: ProviderSpec) -> bool:
    """这家厂商不接受我们传的 temperature。

    opencode 是个网关，背后 38 个上游模型各有各的规矩：`kimi-k3.1-pro`
    只接受 temperature=1，别的值直接 400（"invalid temperature: only 1 is
    allowed for this model"）。逐个模型试探不现实，网关层统一不发，
    用上游默认值 —— 写正文要的发挥空间，默认值本来就够。
    """
    return bool(spec.quirks.get("no_temperature")) or "opencode.ai" in (spec.base_url or "")


# opencode 网关要求每个请求带会话头，否则直接 400：
#   {"type":"MissingSessionID","message":"Request is missing x-opencode-session
#    and cannot be routed efficiently"}
# 它不是鉴权，是路由提示 —— 同一个进程共用一个即可。
_OPENCODE_SESSION = f"snevol-{uuid.uuid4().hex}"


def _headers(spec: ProviderSpec, api_key: str) -> dict[str, str]:
    headers = {"Content-Type": "application/json", "Accept": "text/event-stream"}
    auth = spec.auth
    if auth.type == "bearer" and api_key:
        headers[auth.header or "authorization"] = f"{auth.prefix}{api_key}"
    elif auth.type == "header" and api_key:
        headers[auth.header] = api_key

    # 厂商要求的额外静态头，写在 providers/*.json 的 quirks.headers 里
    for k, v in (spec.quirks.get("headers") or {}).items():
        headers[str(k)] = str(v)

    # 按主机名自动补，不靠每个模型单独配 —— 换模型、加模型都不会再踩
    if "opencode.ai" in (spec.base_url or "") and "x-opencode-session" not in headers:
        headers["x-opencode-session"] = _OPENCODE_SESSION
    return headers


def _cost(model: ModelSpec, usage: Usage) -> float:
    p = model.price
    billed_in = max(usage.input_tokens - usage.cached_tokens, 0)
    return round(
        billed_in / 1_000_000 * p.input
        + usage.cached_tokens / 1_000_000 * (p.cached_input or p.input)
        + usage.output_tokens / 1_000_000 * p.output,
        6,
    )


async def _raise_for_status(resp: httpx.Response, spec: ProviderSpec, model: ModelSpec) -> None:
    body = (await resp.aread()).decode("utf-8", "replace")[:600]
    status = resp.status_code
    code = {401: "auth", 403: "forbidden", 404: "model_not_found", 429: "rate_limit"}.get(
        status, "http_error"
    )
    if status >= 500:
        code = "upstream"
    raise LLMError(
        f"{spec.id}/{model.id} HTTP {status}: {body}",
        code=code,
        retryable=status in (408, 429) or status >= 500,
        status=status,
        provider=spec.id,
        model=model.id,
    )


async def stream(
    spec: ProviderSpec,
    model: ModelSpec,
    req: CompletionRequest,
    api_key: str,
) -> AsyncIterator[StreamEvent]:
    url = spec.base_url.rstrip("/") + "/chat/completions"
    payload = _build_payload(spec, model, req)
    usage = Usage()
    finish = ""

    try:
        async with httpx.AsyncClient(timeout=_TIMEOUT) as client:
            async with client.stream(
                "POST", url, json=payload, headers=_headers(spec, api_key)
            ) as resp:
                if resp.status_code >= 400:
                    await _raise_for_status(resp, spec, model)

                async for line in resp.aiter_lines():
                    if not line or not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        break
                    try:
                        chunk = json.loads(data)
                    except json.JSONDecodeError:
                        continue

                    if err := chunk.get("error"):
                        msg = err.get("message", str(err)) if isinstance(err, dict) else str(err)
                        raise LLMError(f"{spec.id}: {msg}", code="upstream",
                                       retryable=True, provider=spec.id, model=model.id)

                    if raw_usage := chunk.get("usage"):
                        usage.input_tokens = raw_usage.get("prompt_tokens", 0)
                        usage.output_tokens = raw_usage.get("completion_tokens", 0)
                        details = raw_usage.get("prompt_tokens_details") or {}
                        usage.cached_tokens = details.get("cached_tokens", 0)

                    for choice in chunk.get("choices") or []:
                        delta = choice.get("delta") or {}
                        if reasoning := delta.get("reasoning_content") or delta.get("reasoning"):
                            yield StreamEvent(type="reasoning", text=reasoning,
                                              provider=spec.id, model=model.id)
                        if content := delta.get("content"):
                            yield StreamEvent(type="delta", text=content,
                                              provider=spec.id, model=model.id)
                        if fr := choice.get("finish_reason"):
                            finish = fr
    except LLMError:
        raise
    except httpx.HTTPError as exc:
        raise LLMError(f"{spec.id}/{model.id} 连接失败: {exc}", code="network",
                       retryable=True, provider=spec.id, model=model.id) from exc

    if usage.input_tokens or usage.output_tokens:
        usage.cost_usd = _cost(model, usage)
        yield StreamEvent(type="usage", usage=usage, provider=spec.id, model=model.id)
    yield StreamEvent(type="done", finish=finish or "stop", provider=spec.id, model=model.id)


async def probe(spec: ProviderSpec, model: ModelSpec, api_key: str) -> dict[str, Any]:
    url = spec.base_url.rstrip("/") + "/chat/completions"
    payload = {
        "model": model.api_model,
        "messages": [{"role": "user", "content": "ping"}],
        "stream": False,
        "max_tokens": 1,
    }
    try:
        async with httpx.AsyncClient(timeout=httpx.Timeout(30.0)) as client:
            resp = await client.post(url, json=payload, headers=_headers(spec, api_key))
            if resp.status_code >= 400:
                await _raise_for_status(resp, spec, model)
            return {"ok": True, "latency_ms": int(resp.elapsed.total_seconds() * 1000)}
    except LLMError as exc:
        return {"ok": False, "code": exc.code, "message": str(exc)[:300]}
    except httpx.HTTPError as exc:
        return {"ok": False, "code": "network", "message": str(exc)[:300]}


async def call(
    spec: ProviderSpec,
    model: ModelSpec,
    messages: list[dict[str, Any]],
    api_key: str,
    *,
    tools: list[dict[str, Any]] | None = None,
    temperature: float | None = None,
    max_tokens: int | None = None,
    tool_choice: str = "auto",
    reasoning_effort: str = "",
) -> dict[str, Any]:
    """非流式调用，支持工具调用。

    Agent 循环需要拿到完整的 tool_calls 结构，流式分片拼装容易出错，
    所以这条路径刻意不走 stream。
    """
    quirks = spec.quirks
    payload: dict[str, Any] = {
        "model": model.api_model,
        "messages": messages,
        "stream": False,
    }
    field = quirks.get("max_tokens_field", "max_tokens")
    payload[field] = _budget(model, max_tokens)
    if temperature is not None and not _no_temperature(spec):
        payload["temperature"] = temperature
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = tool_choice
    # 只在用户显式选了档位时才带，默认请求保持和以前一模一样
    if reasoning_effort:
        payload["reasoning_effort"] = reasoning_effort

    url = spec.base_url.rstrip("/") + "/chat/completions"

    async def _once(body: dict[str, Any]) -> dict[str, Any]:
        try:
            async with httpx.AsyncClient(timeout=_TIMEOUT) as client:
                resp = await client.post(url, json=body, headers=_headers(spec, api_key))
                if resp.status_code >= 400:
                    text = resp.text[:600]
                    raise LLMError(
                        f"{spec.id}/{model.api_model} HTTP {resp.status_code}: {text}",
                        code={401: "auth", 429: "rate_limit"}.get(resp.status_code, "http_error"),
                        retryable=resp.status_code in (429,) or resp.status_code >= 500,
                        status=resp.status_code, provider=spec.id, model=model.id,
                    )
                try:
                    data = resp.json()
                except ValueError as exc:
                    # 有的网关不管 stream 参数一律回 SSE。直接抛 JSONDecodeError
                    # 会变成「Agent 内部错误」，看不出是谁的问题。
                    raise LLMError(
                        f"{spec.id}/{model.api_model} 返回的不是 JSON（网关可能强制流式）："
                        f"{resp.text[:120]}",
                        code="upstream", retryable=False,
                        provider=spec.id, model=model.id,
                    ) from exc
        except LLMError:
            raise
        except httpx.HTTPError as exc:
            raise LLMError(f"{spec.id}/{model.api_model} 连接失败: {exc}", code="network",
                           retryable=True, provider=spec.id, model=model.id) from exc

        if err := data.get("error"):
            msg = err.get("message", str(err)) if isinstance(err, dict) else str(err)
            raise LLMError(f"{spec.id}: {msg}", code="upstream", retryable=True,
                           provider=spec.id, model=model.id)

        choice = (data.get("choices") or [{}])[0]
        msg = choice.get("message") or {}
        raw_usage = data.get("usage") or {}
        used = Usage(
            input_tokens=raw_usage.get("prompt_tokens", 0),
            output_tokens=raw_usage.get("completion_tokens", 0),
            cached_tokens=(raw_usage.get("prompt_tokens_details") or {}).get("cached_tokens", 0),
        )
        used.cost_usd = _cost(model, used)
        return {
            "content": msg.get("content") or "",
            "reasoning": msg.get("reasoning_content") or "",
            "tool_calls": msg.get("tool_calls") or [],
            "finish": choice.get("finish_reason") or "stop",
            "usage": used.model_dump(),
            "provider": spec.id,
            "model": model.id,
        }

    result = await _once(payload)
    # 正文 0 字 + finish=length 只有一种解释：预算被思维链吃光了。
    # 把上限放到模型声明的最宽，再要一次 —— 放任它返回空串，上层只会当成
    # 「模型说这里没什么可改的」，然后静默产出空结果。
    if not result["content"].strip() and result["finish"] == "length":
        relaxed = dict(payload)
        relaxed[field] = model.ctx_out or 8192
        if relaxed[field] != payload[field]:
            again = await _once(relaxed)
            u1, u2 = result["usage"], again["usage"]
            again["usage"] = {
                k: u1.get(k, 0) + u2.get(k, 0) for k in u1
            }
            result = again
    return result


async def stream_call(
    spec: ProviderSpec,
    model: ModelSpec,
    messages: list[dict[str, Any]],
    api_key: str,
    *,
    tools: list[dict[str, Any]] | None = None,
    temperature: float | None = None,
    max_tokens: int | None = None,
    tool_choice: str = "auto",
    reasoning_effort: str = "",
) -> AsyncIterator[dict[str, Any]]:
    """流式调用，同时拼装 tool_calls。

    逐字吐字和工具调用本来是矛盾的：call() 为了拿到完整 tool_calls 不流式。
    这里两样都要——delta 边收边发，tool_calls 按 index 累积。

    产出：
        {"type": "delta", "text": "..."}      正文增量
        {"type": "reasoning", "text": "..."}  思维链增量
        {"type": "done", "response": {...}}   完整响应（含 usage / tool_calls / finish）
    """
    quirks = spec.quirks
    payload: dict[str, Any] = {
        "model": model.api_model,
        "messages": messages,
        "stream": True,
    }
    field = quirks.get("max_tokens_field", "max_tokens")
    payload[field] = _budget(model, max_tokens)
    if temperature is not None and not _no_temperature(spec):
        payload["temperature"] = temperature
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = tool_choice
    if reasoning_effort:
        payload["reasoning_effort"] = reasoning_effort
    if quirks.get("stream_usage", True):
        payload["stream_options"] = {"include_usage": True}

    url = spec.base_url.rstrip("/") + "/chat/completions"
    usage = Usage()
    finish = ""
    parts: list[str] = []
    calls: dict[int, dict[str, Any]] = {}

    try:
        async with httpx.AsyncClient(timeout=_TIMEOUT) as client:
            async with client.stream(
                "POST", url, json=payload, headers=_headers(spec, api_key)
            ) as resp:
                if resp.status_code >= 400:
                    await _raise_for_status(resp, spec, model)

                async for line in resp.aiter_lines():
                    if not line or not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        break
                    try:
                        chunk = json.loads(data)
                    except json.JSONDecodeError:
                        continue

                    if err := chunk.get("error"):
                        msg = err.get("message", str(err)) if isinstance(err, dict) else str(err)
                        raise LLMError(f"{spec.id}: {msg}", code="upstream",
                                       retryable=True, provider=spec.id, model=model.id)

                    if raw := chunk.get("usage"):
                        usage.input_tokens = raw.get("prompt_tokens", 0) or 0
                        usage.output_tokens = raw.get("completion_tokens", 0) or 0
                        details = raw.get("prompt_tokens_details") or {}
                        usage.cached_tokens = details.get("cached_tokens", 0) or 0

                    for choice in chunk.get("choices") or []:
                        delta = choice.get("delta") or {}
                        if reason := (delta.get("reasoning_content") or delta.get("reasoning")):
                            yield {"type": "reasoning", "text": reason}
                        if text := delta.get("content"):
                            parts.append(text)
                            yield {"type": "delta", "text": text}
                        for tc in delta.get("tool_calls") or []:
                            idx = int(tc.get("index") or 0)
                            slot = calls.setdefault(idx, {
                                "id": "", "type": "function",
                                "function": {"name": "", "arguments": ""},
                            })
                            if tc.get("id"):
                                slot["id"] = tc["id"]
                            fn = tc.get("function") or {}
                            name_piece = fn.get("name") or ""
                            if name_piece:
                                cur = slot["function"]["name"]
                                # 有的网关每个分片都把完整名字重发一遍。
                                # 直接 += 会拼成 read_chapterread_chapter，工具名就废了。
                                if not cur:
                                    slot["function"]["name"] = name_piece
                                elif name_piece != cur and not cur.endswith(name_piece):
                                    slot["function"]["name"] = cur + name_piece
                            if fn.get("arguments"):
                                slot["function"]["arguments"] += fn["arguments"]
                        if fr := choice.get("finish_reason"):
                            finish = fr
    except LLMError:
        raise
    except httpx.HTTPError as exc:
        raise LLMError(f"{spec.id}/{model.id} 连接失败: {exc}", code="network",
                       retryable=True, provider=spec.id, model=model.id) from exc

    if usage.input_tokens or usage.output_tokens:
        usage.cost_usd = _cost(model, usage)

    yield {
        "type": "done",
        "response": {
            "content": "".join(parts),
            "tool_calls": [calls[i] for i in sorted(calls)],
            "usage": {
                "input_tokens": usage.input_tokens,
                "output_tokens": usage.output_tokens,
                "cached_tokens": usage.cached_tokens,
                "cost_usd": usage.cost_usd,
            },
            "finish": finish or "stop",
        },
    }
