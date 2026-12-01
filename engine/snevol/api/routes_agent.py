"""Agent 接口：一次指令，模型自己决定查什么、改什么。

SSE 必须能扛住「长时间没话说」：并行委派两个子代理时，引擎可能要一两分钟才产出
下一个事件。这段时间连接上没有任何字节，客户端或中间层会判定空闲并断开
（客户端表现就是 `Connection closed while receiving data`）。所以这里在等待事件
的间隙每 8 秒补一个 SSE 注释行当心跳。
"""

from __future__ import annotations

import asyncio
import json
from typing import Any, Callable

from fastapi import APIRouter, Depends
from fastapi.responses import StreamingResponse
from pydantic import BaseModel

from ..agent import runner

HEARTBEAT_SECONDS = 8


class AgentRequest(BaseModel):
    project_id: str
    instruction: str
    model: str = ""
    chapter_id: str = ""
    allow_dangerous: bool = False   # 危险动作（整章覆盖、改账本）需显式授权
    token_budget: int = 0           # 本次运行的 token 上限，0 用默认
    reasoning_effort: str = ""      # low / medium / high；空 = 不带这个参数


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.post("/v1/agent/run")
    async def agent_run(body: AgentRequest) -> StreamingResponse:
        async def gen():
            queue: asyncio.Queue[dict[str, Any] | None] = asyncio.Queue()

            async def pump() -> None:
                try:
                    async for event in runner.run(
                        body.project_id,
                        body.instruction,
                        body.model,
                        body.chapter_id,
                        body.allow_dangerous,
                        body.token_budget,
                        body.reasoning_effort,
                    ):
                        await queue.put(event)
                except Exception as exc:  # noqa: BLE001 - 任何内部异常都要变成可读事件
                    await queue.put({"type": "error", "message": f"引擎内部错误：{exc}"})
                finally:
                    await queue.put(None)

            task = asyncio.create_task(pump())
            try:
                while True:
                    try:
                        item = await asyncio.wait_for(queue.get(),
                                                      timeout=HEARTBEAT_SECONDS)
                    except asyncio.TimeoutError:
                        # SSE 注释行：客户端解析时会跳过，但能保住连接
                        yield ": ping\n\n"
                        continue
                    if item is None:
                        break
                    yield "data: " + json.dumps(item, ensure_ascii=False) + "\n\n"
            finally:
                task.cancel()

        return StreamingResponse(
            gen(),
            media_type="text/event-stream",
            headers={
                "Cache-Control": "no-cache",
                "Connection": "keep-alive",
                "X-Accel-Buffering": "no",
            },
        )

    return router
