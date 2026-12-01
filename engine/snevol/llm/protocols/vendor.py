"""把厂商直连适配器接进 Snevol 的协议层。

路由层只认 `(spec, model, req, api_key)` 这套签名；厂商直连不吃 api_key
（凭据在 JetHub 落盘的 credentials.yaml 里），所以这里做一层薄桥接：

    spec.quirks = {"vendor": "codebuddy", "account": "BUDDY_ACCOUNT_xxx"(可选)}

- 不指定 account 时取该厂商第一个未过期账号（`creds.first_usable`）。
- 非流式 `call` 由"把流收完"实现：上游（CodeBuddy）本身不接受非流式。
- 工具调用本轮**不支持**：适配器只解析文本与思维链，`tool_calls` 恒为空。
  需要工具的 agent 任务请继续走 JetHub 网关，等适配器补齐再说。
"""

from __future__ import annotations

from collections.abc import AsyncIterator
from typing import Any

from ..registry import ModelSpec, ProviderSpec
from ..types import CompletionRequest, LLMError, StreamEvent, Usage
from ..vendors import VendorError, get as get_vendor
from ..vendors import creds as vendor_creds


def _account(spec: ProviderSpec):
    vendor = str(spec.quirks.get("vendor") or "")
    wanted = str(spec.quirks.get("account") or "")
    if wanted:
        cred = vendor_creds.credential(wanted)
        if cred is None:
            raise LLMError(f"{vendor}: 找不到账号凭据 {wanted}", code="no_key",
                           provider=spec.id)
    else:
        cred = vendor_creds.first_usable(vendor)
        if cred is None:
            raise LLMError(
                f"{vendor}: 没有可用账号（去 设置 › JetHub 登录一次）",
                code="no_key", provider=spec.id,
            )
    # 把选中的账号昵称写回 quirks：积分结算要靠它把"这一轮用了哪个号"对到
    # JetHub 的 accountId 上（直连时路由层只知道厂商，不知道具体账号）。
    spec.quirks["account_nickname"] = str(cred.get("nickname") or "")
    return cred


def _messages(req: CompletionRequest) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    if req.system:
        out.append({"role": "system", "content": req.system})
    out.extend({"role": m.role.value, "content": m.content} for m in req.messages)
    return out


def _opts(req: CompletionRequest) -> dict[str, Any]:
    return {
        "max_tokens": req.max_tokens,
        "temperature": req.temperature,
        "stop": req.stop,
        "reasoning_effort": req.reasoning_effort or None,
    }


async def stream(spec: ProviderSpec, model: ModelSpec, req: CompletionRequest,
                 api_key: str) -> AsyncIterator[StreamEvent]:
    vendor = str(spec.quirks.get("vendor") or "")
    adapter = get_vendor(vendor)
    try:
        cred = _account(spec)
    except LLMError as exc:
        yield exc.to_event()
        return

    usage = Usage()
    finish = ""
    try:
        async for ev in adapter.stream(cred, model.api_model, _messages(req), **_opts(req)):
            kind = ev.get("type")
            if kind == "delta":
                yield StreamEvent(type="delta", text=ev.get("text", ""),
                                  provider=spec.id, model=model.id)
            elif kind == "reasoning":
                yield StreamEvent(type="reasoning", text=ev.get("text", ""),
                                  provider=spec.id, model=model.id)
            elif kind == "usage":
                usage.input_tokens = int(ev.get("input_tokens") or 0)
                usage.output_tokens = int(ev.get("output_tokens") or 0)
                usage.cached_tokens = int(ev.get("cached_tokens") or 0)
            elif kind == "done":
                finish = str(ev.get("finish") or "stop")
    except VendorError as exc:
        raise LLMError(str(exc), code=exc.kind, retryable=exc.retryable,
                       status=exc.status or None, provider=spec.id, model=model.id) from exc

    if usage.input_tokens or usage.output_tokens:
        yield StreamEvent(type="usage", usage=usage, provider=spec.id, model=model.id)
    yield StreamEvent(type="done", finish=finish or "stop", provider=spec.id, model=model.id)


async def call(spec: ProviderSpec, model: ModelSpec, messages: list[dict[str, Any]],
               api_key: str, *, tools: list[dict[str, Any]] | None = None,
               temperature: float | None = None, max_tokens: int | None = None,
               tool_choice: str = "auto", reasoning_effort: str = "") -> dict[str, Any]:
    """非流式：把流收完。工具调用不支持，明确返回空列表而不是假装有。"""
    vendor = str(spec.quirks.get("vendor") or "")
    adapter = get_vendor(vendor)
    cred = _account(spec)

    parts: list[str] = []
    reasoning: list[str] = []
    usage = Usage()
    finish = "stop"
    try:
        async for ev in adapter.stream(
            cred, model.api_model, messages,
            max_tokens=max_tokens, temperature=temperature,
            reasoning_effort=reasoning_effort or None,
        ):
            kind = ev.get("type")
            if kind == "delta":
                parts.append(ev.get("text", ""))
            elif kind == "reasoning":
                reasoning.append(ev.get("text", ""))
            elif kind == "usage":
                usage.input_tokens = int(ev.get("input_tokens") or 0)
                usage.output_tokens = int(ev.get("output_tokens") or 0)
                usage.cached_tokens = int(ev.get("cached_tokens") or 0)
            elif kind == "done":
                finish = str(ev.get("finish") or "stop")
    except VendorError as exc:
        raise LLMError(str(exc), code=exc.kind, retryable=exc.retryable,
                       status=exc.status or None, provider=spec.id, model=model.id) from exc

    return {
        "content": "".join(parts),
        "reasoning": "".join(reasoning),
        "tool_calls": [],
        "finish": finish,
        "usage": usage.model_dump(),
        "provider": spec.id,
        "model": model.id,
    }


async def stream_call(spec: ProviderSpec, model: ModelSpec, messages: list[dict[str, Any]],
                      api_key: str, **kwargs: Any) -> AsyncIterator[dict[str, Any]]:
    """给 agent 循环用的流式版本；同样没有 tool_calls。"""
    vendor = str(spec.quirks.get("vendor") or "")
    adapter = get_vendor(vendor)
    cred = _account(spec)
    parts: list[str] = []
    usage = Usage()
    finish = "stop"
    async for ev in adapter.stream(
        cred, model.api_model, messages,
        max_tokens=kwargs.get("max_tokens"), temperature=kwargs.get("temperature"),
        reasoning_effort=kwargs.get("reasoning_effort") or None,
    ):
        kind = ev.get("type")
        if kind == "delta":
            parts.append(ev.get("text", ""))
            yield {"type": "delta", "text": ev.get("text", "")}
        elif kind == "reasoning":
            yield {"type": "reasoning", "text": ev.get("text", "")}
        elif kind == "usage":
            usage.input_tokens = int(ev.get("input_tokens") or 0)
            usage.output_tokens = int(ev.get("output_tokens") or 0)
        elif kind == "done":
            finish = str(ev.get("finish") or "stop")
    yield {
        "type": "done",
        "response": {
            "content": "".join(parts),
            "tool_calls": [],
            "usage": usage.model_dump(),
            "finish": finish,
        },
    }


async def probe(spec: ProviderSpec, model: ModelSpec, api_key: str) -> dict[str, Any]:
    vendor = str(spec.quirks.get("vendor") or "")
    try:
        adapter = get_vendor(vendor)
        cred = _account(spec)
    except (LLMError, VendorError) as exc:
        return {"ok": False, "code": "bad_config", "message": str(exc)[:300]}
    return await adapter.probe(cred, model.api_model)
