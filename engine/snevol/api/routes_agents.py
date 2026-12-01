"""多 Agent 流水线接口。事件按 SSE 推送，前端能看到每个角色在干什么。"""

from __future__ import annotations

import json
from typing import Any, Callable

from fastapi import APIRouter, Depends
from fastapi.responses import StreamingResponse
from pydantic import BaseModel

from ..agents import pipeline


class WriteReq(BaseModel):
    project_id: str
    count: int = 1
    model: str = ""
    hint: str = ""


class InspireReq(BaseModel):
    project_id: str
    problem: str
    model: str = ""


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    def _sse(gen) -> StreamingResponse:
        async def run():
            async for ev in gen:
                yield "data: " + json.dumps(ev, ensure_ascii=False) + "\n\n"

        return StreamingResponse(
            run(),
            media_type="text/event-stream",
            headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
        )

    @router.post("/v1/agents/outline")
    async def agents_outline(body: WriteReq) -> StreamingResponse:
        """只跑到总策划，先把卷纲拿出来给人过目。"""
        return _sse(pipeline.plan_volume(body.project_id, body.count, body.model, body.hint))

    @router.post("/v1/agents/write")
    async def agents_write(body: WriteReq) -> StreamingResponse:
        """完整流水线：策划 → 构思 → 写作 ⇄ 审阅。"""
        return _sse(pipeline.write_volume(body.project_id, body.count, body.model, body.hint))

    @router.post("/v1/agents/inspire")
    async def agents_inspire(body: InspireReq) -> StreamingResponse:
        return _sse(pipeline.inspire(body.project_id, body.problem, body.model))

    return router
