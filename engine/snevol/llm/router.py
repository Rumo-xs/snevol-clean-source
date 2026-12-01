"""模型路由：按能力选型、失败降级、用量记账。

上层只声明"要什么能力"，不关心是哪家厂商。
"""

from __future__ import annotations

import time
from collections.abc import AsyncIterator

from ..store import db
from . import credits, protocols
from .registry import ModelSpec, ProviderSpec, registry
from .types import CompletionRequest, LLMError, StreamEvent, Usage

MAX_FALLBACK = 3
ADAPTERS = {
    "openai": protocols.openai_compat,
    "custom": protocols.openai_compat,
    "anthropic": protocols.anthropic,
    "gemini": protocols.gemini,
    # 厂商直连：凭据来自 JetHub 登录结果，请求直接发厂商，不经网关
    "vendor": protocols.vendor,
}

# 短时熔断：连不上的厂商不该每次请求都白撞一遍（实测本地 Ollama 未运行时
# 每次要多等两次 3 秒超时）。冷却期内把它排到候选链末尾，而不是直接删掉。
_COOLDOWN_SEC = 90.0
_MAX_FAILURES = 2
_failures: dict[str, tuple[int, float]] = {}


def _cooling(provider_id: str) -> bool:
    count, ts = _failures.get(provider_id, (0, 0.0))
    return count >= _MAX_FAILURES and (time.time() - ts) < _COOLDOWN_SEC


def _note_failure(provider_id: str) -> None:
    count, _ = _failures.get(provider_id, (0, 0.0))
    _failures[provider_id] = (count + 1, time.time())


def _note_success(provider_id: str) -> None:
    _failures.pop(provider_id, None)


def _split_model_ref(req: CompletionRequest) -> tuple[str, str] | None:
    """支持 "provider/model" 或 provider + model 两种显式指定。"""
    if req.model and "/" in req.model:
        pid, mid = req.model.split("/", 1)
        return pid, mid
    if req.provider and req.model:
        return req.provider, req.model
    if req.model:
        for spec in registry.all():
            if spec.model(req.model):
                return spec.id, req.model
    return None


# 记账类任务：抽摘要 / 抽事实 / 抽状态 / 体检。这些活儿要的是「照着正文抄」，
# 推理链不产生任何额外价值，却和正文共用同一份 max_tokens。
# 实测 ds-v4-pro 抽一章事实：7000 预算全被思维链吃光 → 正文 0 字 → 解析出 0 条；
# 去掉上限又会让它对着 4 千字正文想五分钟以上（一章四五分钟，34 章没法跑）。
# 结论：这类任务换同厂商的非推理模型，结果一样、成本低一个量级、快几十倍。
BOOKKEEPING_TASKS = {
    "chapter.digest", "facts.extract", "state.extract", "chapter.review",
}


def _family(model_id: str) -> str:
    """「buddy/deepseek-v4-pro」→「deepseek」。用来在同族里找轻量替身。"""
    leaf = model_id.rsplit("/", 1)[-1].lower()
    return leaf.split("-")[0].split(".")[0].split("_")[0]


def _light_for_bookkeeping(spec: ProviderSpec, model: ModelSpec,
                           req: CompletionRequest) -> ModelSpec:
    if req.task not in BOOKKEEPING_TASKS:
        return model
    if "reasoning" not in (model.caps or []):
        return model
    cands = [
        m for m in spec.models
        if m.id != model.id
        and "chat" in (m.caps or [])
        and "reasoning" not in (m.caps or [])
        # 单价 0 的通常是没配好的本地端点或空转的聚合网关，选它只会静默失败
        and (m.price.input + m.price.output) > 0
        and not m.deprecated
    ]
    if not cands:
        return model          # 厂商里没有非推理模型，只能硬着头皮用原模型
    fam = _family(model.id)
    # 同族优先（ds 的推理版 → ds 的轻量版），其次挑最便宜的
    cands.sort(key=lambda m: (0 if _family(m.id) == fam else 1,
                              m.price.input + m.price.output))
    return cands[0]


def resolve_chain(req: CompletionRequest) -> list[tuple[ProviderSpec, ModelSpec]]:
    explicit = _split_model_ref(req)
    if explicit:
        pid, mid = explicit
        spec = registry.get(pid)
        if spec is None:
            raise LLMError(f"未知厂商: {pid}", code="bad_request")
        model = spec.model(mid)
        if model is None:
            raise LLMError(f"厂商 {pid} 下没有模型 {mid}", code="bad_request")
        return [(spec, _light_for_bookkeeping(spec, model, req))]
    return registry.candidates(req.caps, req.tokens_hint)[:MAX_FALLBACK]


async def stream(req: CompletionRequest) -> AsyncIterator[StreamEvent]:
    """流式补全。第一个 delta 之前允许降级；一旦已产出内容则不再切换，避免重复。"""
    chain = resolve_chain(req)
    if not chain:
        yield StreamEvent(
            type="error", code="no_model",
            message="没有满足条件的模型：请先在 Providers 里配置厂商密钥，"
                    f"或降低能力要求 {req.caps}",
        )
        return

    # 熔断中的厂商排到末尾：仍然保留机会，但不再让它拖慢每一次请求
    chain.sort(key=lambda pair: _cooling(pair[0].id))

    last_error: LLMError | None = None
    for spec, model in chain:
        api_key = registry.resolve_key(spec.id)
        adapter = ADAPTERS.get(spec.protocol or "openai")
        if adapter is None:
            last_error = LLMError(f"未知协议 {spec.protocol}", code="bad_config",
                                  provider=spec.id, model=model.id)
            continue

        started = time.perf_counter()
        produced = False
        usage = Usage()
        failed: LLMError | None = None
        deferred_done = None

        try:
            async for event in adapter.stream(spec, model, req, api_key):
                if event.type == "usage" and event.usage:
                    usage = event.usage
                if event.type in ("delta", "reasoning") and event.text:
                    produced = True
                # done 要压到最后再发：它得带上 run_id，而 run_id 只有记完账才有
                if event.type == "done":
                    deferred_done = event
                    continue
                yield event
        except LLMError as exc:
            failed = exc
            last_error = exc

        elapsed = int((time.perf_counter() - started) * 1000)
        run_id = db.record_run(
            task=req.task, provider=spec.id, model=model.id,
            input_tokens=usage.input_tokens, output_tokens=usage.output_tokens,
            cached_tokens=usage.cached_tokens, cost_usd=usage.cost_usd,
            ok=failed is None, error=str(failed) if failed else "", duration_ms=elapsed,
            project_id=req.project_id,
        )

        # 积分制厂商：后台差分结算，不阻塞这一轮的结束事件
        channel = credits.channel_of(spec, model)
        if channel and failed is None:
            credits.settle_async(
                run_id=run_id, channel=channel,
                account_id=str(spec.quirks.get("account") or ""),
                account_nickname=str(spec.quirks.get("account_nickname") or ""),
                provider=spec.id, model=model.id, task=req.task,
                project_id=req.project_id,
            )

        if deferred_done is not None:
            yield deferred_done.model_copy(update={"run_id": run_id,
                                                   "provider": spec.id,
                                                   "model": model.id})
        if failed is None:
            _note_success(spec.id)
            return
        _note_failure(spec.id)
        if produced:
            # 已吐过正文，不能重试（会重复），直接把错误抛给前端
            yield failed.to_event()
            return

    if last_error is not None:
        yield last_error.to_event()
    else:
        yield StreamEvent(type="error", code="no_model", message="所有候选模型均不可用")


async def _collect(req: CompletionRequest) -> tuple[str, Usage, str, str, str]:
    """收流并拼出完整正文。额外返回 finish_reason —— 它区分「模型说完了」和「被截断了」。"""
    parts: list[str] = []
    usage = Usage()
    provider = model_id = finish = ""
    async for event in stream(req):
        if event.type == "delta":
            parts.append(event.text)
        elif event.type == "usage" and event.usage:
            usage = event.usage
            provider, model_id = event.provider, event.model
        elif event.type == "done":
            finish = event.finish or ""
            provider = provider or event.provider
            model_id = model_id or event.model
        elif event.type == "error":
            raise LLMError(event.message, code=event.code, retryable=event.retryable)
    return "".join(parts), usage, provider, model_id, finish


def _add_usage(a: Usage, b: Usage) -> Usage:
    return Usage(
        input_tokens=a.input_tokens + b.input_tokens,
        output_tokens=a.output_tokens + b.output_tokens,
        cached_tokens=a.cached_tokens + b.cached_tokens,
        cost_usd=a.cost_usd + b.cost_usd,
    )


async def complete(req: CompletionRequest) -> tuple[str, Usage, str, str]:
    """非流式封装，返回 (text, usage, provider, model)。供 agent 内部结构化调用。

    这里必须对「正文 0 字 + finish=length」负责：推理模型会把整个 max_tokens
    烧在思维链上，正文一个字都不剩，调用方拿到空串只会当成「什么都没有」，
    于是摘要/事实/状态静默变空——这个坑埋过一次，别再让它无声无息。
    """
    text, usage, provider, model_id, finish = await _collect(req)
    if not text.strip() and finish == "length" and req.max_tokens:
        text, again, provider, model_id, finish = await _collect(
            req.model_copy(update={"max_tokens": None})
        )
        usage = _add_usage(usage, again)
    if not text.strip() and finish == "length" and not req.meta.get("allow_empty"):
        raise LLMError(
            "模型把输出预算全用在思维链上，正文 0 字（finish=length）",
            code="empty", model=model_id,
        )
    return text, usage, provider, model_id


async def probe(provider_id: str, model_id: str) -> dict:
    spec = registry.get(provider_id)
    if spec is None:
        return {"ok": False, "code": "not_found", "message": f"未知厂商 {provider_id}"}
    model = spec.model(model_id)
    if model is None:
        return {"ok": False, "code": "not_found", "message": f"未知模型 {model_id}"}
    key = registry.resolve_key(provider_id)
    if not key:
        return {"ok": False, "code": "no_key", "message": "未配置 API Key"}
    adapter = ADAPTERS.get(spec.protocol or "openai")
    if adapter is None:
        return {"ok": False, "code": "bad_config", "message": f"未知协议 {spec.protocol}"}
    return await adapter.probe(spec, model, key)
