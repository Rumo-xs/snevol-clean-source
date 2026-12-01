"""模型偏好的读写接口。"""

from __future__ import annotations

from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel

from ..store import prefs


class ModelPrefBody(BaseModel):
    ref: str
    ctx: str | None = None
    effort: str | None = None


class AgentModelBody(BaseModel):
    agent: str
    ref: str = ""


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/prefs")
    async def read_prefs() -> dict[str, Any]:
        return {"ok": True, **prefs.to_dict()}

    @router.put("/v1/prefs/model")
    async def write_model_pref(body: ModelPrefBody) -> dict[str, Any]:
        try:
            prefs.set_model(body.ref, body.ctx, body.effort)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:  # noqa: BLE001 - 校验失败按 400 回，消息给用户看
            raise HTTPException(status_code=400, detail=f"档位不合法：{exc}") from exc
        return {"ok": True, **prefs.to_dict()}

    @router.put("/v1/prefs/agent")
    async def write_agent_model(body: AgentModelBody) -> dict[str, Any]:
        try:
            prefs.set_agent_model(body.agent, body.ref)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": True, **prefs.to_dict()}

    return router
