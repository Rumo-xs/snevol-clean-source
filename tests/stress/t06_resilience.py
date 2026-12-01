"""鲁棒性：上游返回畸形/异常时，适配器不能崩，要降级成结构化错误。

做法是起一个假上游，用请求头 x-mock-mode 控制它返回什么。
比 mock 掉 httpx 更真实 —— 走完整的 HTTP + SSE 链路。
"""

import asyncio
import threading
import time

from .harness import ROOT  # noqa: F401 - 触发 sys.path 设置

MOCK_PORT = 8799
_base_ready = False


def _ensure_mock() -> None:
    """在后台线程里起假上游。"""
    global _base_ready
    if _base_ready:
        return

    import uvicorn
    from fastapi import FastAPI, Request
    from fastapi.responses import JSONResponse, StreamingResponse

    app = FastAPI()

    async def sse(events: list[str]):
        for e in events:
            yield e
            await asyncio.sleep(0.005)

    @app.post("/v1/chat/completions")
    async def chat(request: Request):
        mode = request.headers.get("x-mock-mode", "ok")
        if mode == "500":
            return JSONResponse({"error": {"message": "boom"}}, status_code=500)
        if mode == "429":
            return JSONResponse({"error": {"message": "slow down"}}, status_code=429)
        if mode == "401":
            return JSONResponse({"error": {"message": "bad key"}}, status_code=401)
        if mode == "bad_json":
            return StreamingResponse(sse([
                "data: {not json}\n\n",
                "data: {\"choices\":[]}\n\n",
                "data: [DONE]\n\n",
            ]), media_type="text/event-stream")
        if mode == "empty":
            return StreamingResponse(sse(["data: [DONE]\n\n"]),
                                     media_type="text/event-stream")
        if mode == "no_choices":
            return StreamingResponse(sse([
                "data: {\"choices\":null}\n\n",
                "data: {\"choices\":[{\"delta\":{}}]}\n\n",
                "data: [DONE]\n\n",
            ]), media_type="text/event-stream")
        if mode == "slow":
            async def slow():
                await asyncio.sleep(3)
                yield "data: {\"choices\":[{\"delta\":{\"content\":\"迟到\"}}]}\n\n"
                yield "data: [DONE]\n\n"
            return StreamingResponse(slow(), media_type="text/event-stream")
        if mode == "huge":
            chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"字\"}}]}\n\n"
            return StreamingResponse(sse([chunk] * 500 + ["data: [DONE]\n\n"]),
                                     media_type="text/event-stream")
        return StreamingResponse(sse([
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n",
            "data: {\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n",
            "data: [DONE]\n\n",
        ]), media_type="text/event-stream")

    config = uvicorn.Config(app, host="127.0.0.1", port=MOCK_PORT, log_level="error")
    server = uvicorn.Server(config)

    def run() -> None:
        asyncio.run(server.serve())

    threading.Thread(target=run, daemon=True).start()
    for _ in range(60):
        if server.started:
            break
        time.sleep(0.05)
    _base_ready = True


def _spec():
    from snevol.llm.registry import ModelSpec, ProviderSpec

    spec = ProviderSpec(id="mock", label="Mock", protocol="openai",
                        base_url=f"http://127.0.0.1:{MOCK_PORT}/v1")
    model = ModelSpec(id="mock-1", label="Mock", ctx_in=8000, ctx_out=1000,
                      caps=["chat"])
    return spec, model


async def _collect(mode: str) -> list:
    from snevol.llm.protocols import openai_compat
    from snevol.llm.types import CompletionRequest, Message

    spec, model = _spec()
    req = CompletionRequest(messages=[Message.user("hi")])
    # 用 patch 注入 mock 头。改 adapter 签名不值得，测试里临时替换最省事。
    original = openai_compat._headers

    def patched(s, key):
        h = original(s, key)
        h["x-mock-mode"] = mode
        return h

    openai_compat._headers = patched
    try:
        events = []
        async for ev in openai_compat.stream(spec, model, req, "k"):
            events.append(ev)
        return events
    finally:
        openai_compat._headers = original


def _run(mode: str) -> list:
    _ensure_mock()
    return asyncio.run(_collect(mode))


def normal_stream():
    evs = _run("ok")
    text = "".join(e.text for e in evs if e.type == "delta")
    usage = next((e.usage for e in evs if e.type == "usage"), None)
    assert text == "你好", f"正常流丢了内容：{text!r}"
    assert usage is not None and usage.input_tokens == 5, "usage 没解析出来"
    return f"{len(evs)} 个事件"


def bad_json_tolerated():
    evs = _run("bad_json")
    kinds = {e.type for e in evs}
    assert "done" in kinds, f"坏 JSON 后没有正常收尾：{kinds}"
    return f"事件 {[e.type for e in evs]}"


def empty_stream():
    evs = _run("empty")
    assert evs[-1].type == "done", f"空流没有 done：{[e.type for e in evs]}"
    assert not [e for e in evs if e.type == "delta"], "空流却产出了内容"
    return "done 收尾"


def null_choices_tolerated():
    evs = _run("no_choices")
    assert evs[-1].type == "done" or evs[-1].type == "error", "choices 为 null 时崩了"
    return f"{[e.type for e in evs]}"


def http_500_maps():
    from snevol.llm.types import LLMError

    try:
        _run("500")
        raise AssertionError("500 没有抛错")
    except LLMError as exc:
        assert exc.code == "upstream", f"500 映射成 {exc.code}"
        assert exc.retryable is True, "5xx 应可重试"
        return f"code={exc.code} retryable=True"


def http_429_maps():
    from snevol.llm.types import LLMError

    try:
        _run("429")
        raise AssertionError("429 没有抛错")
    except LLMError as exc:
        assert exc.code == "rate_limit", f"429 映射成 {exc.code}"
        assert exc.retryable is True
        return f"code={exc.code}"


def http_401_maps():
    from snevol.llm.types import LLMError

    try:
        _run("401")
        raise AssertionError("401 没有抛错")
    except LLMError as exc:
        assert exc.code == "auth", f"401 映射成 {exc.code}"
        assert exc.retryable is False, "鉴权错误不该重试"
        return f"code={exc.code} retryable=False"


def huge_stream():
    evs = _run("huge")
    text = "".join(e.text for e in evs if e.type == "delta")
    assert len(text) == 500, f"500 个分片只收到 {len(text)}"
    return f"{len(text)} 字"


CASES = [
    ("正常流解析", normal_stream),
    ("坏 JSON 不致崩", bad_json_tolerated),
    ("空流正常收尾", empty_stream),
    ("choices 为 null", null_choices_tolerated),
    ("500 映射 upstream", http_500_maps),
    ("429 映射 rate_limit", http_429_maps),
    ("401 映射 auth", http_401_maps),
    ("500 个分片不丢", huge_stream),
]
