"""HTTP 接口层。只做参数校验与转发，不写业务逻辑。"""

from __future__ import annotations

import asyncio
import json
import os
import time
from contextlib import asynccontextmanager
from typing import Any

from fastapi import Depends, FastAPI, Header, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse, StreamingResponse

from ..llm import router
from ..llm.registry import registry
from ..llm.types import CompletionRequest, Message
from ..store import db

VERSION = "0.1.0"

# 宿主 RPC 的「第一条连接」很贵：实测 1300ms，之后同一条连接上 3–6ms。
# 用户感知就是「点开 JetHub 设置白等一秒多」。这里在引擎启动后预热一次，
# 把这笔钱花在没人看着的时候。
_WARM_METHODS = ("provider.getOrder", "gateway.getEnabled", "usage.autoCheckin")


async def _warm_jethub() -> None:
    if os.environ.get("SNEVOL_JETHUB") == "0":
        return
    from ..llm import jethub_rpc, jethub_sidecar

    # 侧载是后台线程，冷启动到网关绑端口约 5 秒；等它就绪再预热，
    # 否则第一枪打在空气里，用户点开页面还是冷的。
    deadline = time.time() + 45
    while time.time() < deadline and not jethub_sidecar.active():
        await asyncio.sleep(0.5)
    if not jethub_sidecar.active():
        return
    for method in _WARM_METHODS:
        try:
            await jethub_rpc.call(method, {}, timeout=20)
        except Exception:  # noqa: BLE001 - 预热失败不影响任何功能
            return
    # 顺手落一次「积分基线」。差分记账要的是「本轮之前」的数字：
    # 没有基线，第一轮永远记不上，账本空着，看起来就像记账坏了。
    try:
        from ..llm import credits as credits_mod

        order = (await jethub_rpc.call("provider.getOrder", {}, timeout=15) or {}).get("order") or []
        status = await jethub_rpc.call("provider.status",
                                       {"providers": [str(x) for x in order]}, timeout=20)
        rows = (status or {}).get("statuses") or {}
        targets = [cid for cid, st in rows.items()
                   if int(((st or {}).get("accounts") or {}).get("total") or 0) > 0]
        await asyncio.gather(
            *(asyncio.to_thread(credits_mod.snapshot, cid) for cid in targets),
            return_exceptions=True,
        )
    except Exception:  # noqa: BLE001
        pass


@asynccontextmanager
async def _lifespan(_app: FastAPI):
    task = asyncio.create_task(_warm_jethub(), name="snevol-warm")
    try:
        yield
    finally:
        task.cancel()


def create_app(token: str) -> FastAPI:
    app = FastAPI(title="<NICKNAME> Engine", version=VERSION, docs_url=None, redoc_url=None,
                  lifespan=_lifespan)

    @app.exception_handler(ValueError)
    async def _value_error(_request: Request, exc: ValueError):
        # 业务校验一律用 ValueError：统一翻成 400，别让它们变成 500
        return JSONResponse(status_code=400, content={"detail": str(exc)})

    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_methods=["*"],
        allow_headers=["*"],
    )

    async def auth(x_snevol_token: str = Header(default="")) -> None:
        if token and x_snevol_token != token:
            raise HTTPException(status_code=401, detail="invalid token")

    @app.get("/health")
    async def health() -> dict[str, Any]:
        return {"ok": True, "version": VERSION, "providers": len(registry.all())}

    @app.get("/v1/providers", dependencies=[Depends(auth)])
    async def list_providers() -> dict[str, Any]:
        masked = registry.masked_keys()
        return {
            "providers": [
                {
                    "id": p.id,
                    "label": p.label or p.id,
                    "protocol": p.protocol,
                    "base_url": p.base_url,
                    "enabled": p.enabled,
                    "source": registry.source(p.id),
                    "has_key": registry.has_key(p.id),
                    "key_masked": masked.get(p.id, ""),
                    "auth": p.auth.model_dump(),
                    "notes": p.notes,
                    "quirks": p.quirks,
                    "models": [m.model_dump() for m in p.models],
                }
                for p in registry.all()
            ],
            "errors": registry.errors,
        }

    @app.post("/v1/providers/reload", dependencies=[Depends(auth)])
    async def reload_providers() -> dict[str, Any]:
        registry.reload()
        return {"ok": True, "count": len(registry.all()), "errors": registry.errors}

    # model_id 走 :path —— 网关型厂商的模型名本身带斜杠（jethub 的
    # `buddy/deepseek-v4.1-flash`），普通路径参数会被 Starlette 在解码
    # %2F 后拆成两段，直接 404。:path 允许斜杠并靠尾部 /probe 回溯定位。
    @app.post("/v1/providers/{provider_id}/models/{model_id:path}/probe", dependencies=[Depends(auth)])
    async def probe_model(provider_id: str, model_id: str) -> dict[str, Any]:
        return await router.probe(provider_id, model_id)

    @app.post("/v1/llm/stream", dependencies=[Depends(auth)])
    async def llm_stream(req: CompletionRequest) -> StreamingResponse:
        from ..project import context as project_context
        from ..project import store as project_store

        pack = None
        if req.project_id:
            project = project_store.get(req.project_id)
            if project is None:
                async def err():
                    payload = {"type": "error", "code": "no_project",
                               "message": f"项目不存在: {req.project_id}"}
                    yield f"data: {json.dumps(payload, ensure_ascii=False)}\n\n"

                return StreamingResponse(err(), media_type="text/event-stream")

            instruction = req.messages[-1].content if req.messages else ""
            # 装配要读上一章 / 本章 / 知识库检索，是同步 CPU 活；放在协程里会
            # 卡住整条事件循环（别的请求、SSE 心跳一起停）。
            pack = await asyncio.to_thread(
                project_context.assemble,
                project,
                task=req.task,
                instruction=instruction,
                chapter_id=req.chapter_id,
                selection=req.selection,
            )
            req = req.model_copy(update={
                "system": pack.system,
                "messages": [Message.user(pack.user)],
            })

        async def gen():
            if pack is not None:
                # 先把上下文构成推给前端，仪表盘据此显示"这次喂了多少字、由什么组成"
                yield "data: " + json.dumps({
                    "type": "context",
                    "task": pack.task,
                    "total_chars": pack.total_chars,
                    "blocks": pack.manifest(),
                }, ensure_ascii=False) + "\n\n"
            async for event in router.stream(req):
                yield event.to_sse()

        return StreamingResponse(
            gen(),
            media_type="text/event-stream",
            headers={
                "Cache-Control": "no-cache",
                "Connection": "keep-alive",
                "X-Accel-Buffering": "no",
            },
        )

    @app.post("/v1/llm/complete", dependencies=[Depends(auth)])
    async def llm_complete(req: CompletionRequest) -> dict[str, Any]:
        try:
            text, usage, provider, model = await router.complete(req)
        except Exception as exc:  # noqa: BLE001 - 顶层统一转结构化错误
            return {"ok": False, "error": str(exc)}
        return {
            "ok": True,
            "text": text,
            "usage": usage.model_dump(),
            "provider": provider,
            "model": model,
        }

    @app.get("/v1/usage", dependencies=[Depends(auth)])
    async def usage(days: int = 0, project_id: str = "") -> dict[str, Any]:
        # days=0 表示全部历史（永久保存）；project_id 为空则跨项目合计
        return db.usage_summary(days=days, project_id=project_id)

    @app.get("/v1/usage/recent", dependencies=[Depends(auth)])
    async def usage_recent(limit: int = 50, days: int = 7) -> dict[str, Any]:
        return {"runs": db.recent_runs(limit, days)}

    @app.get("/v1/usage/last", dependencies=[Depends(auth)])
    async def usage_last() -> dict[str, Any]:
        runs = db.recent_runs(1)
        return {"run": runs[0] if runs else None}

    from .routes_agent import create_router as create_agent_router
    from .routes_agents import create_router as create_agents_router
    from .routes_knowledge import create_router as create_knowledge_router
    from .routes_prefs import create_router as create_prefs_router
    from .routes_writing import create_router as create_writing_router
    from .routes_projects import create_router as create_projects_router
    from .routes_providers import create_router as create_providers_router
    from .routes_skills import create_router as create_skills_router
    from .routes_jethub import create_router as create_jethub_router
    from .routes_system import create_router as create_system_router
    from .routes_workspace import create_router as create_workspace_router
    from .routes_tts import create_router as create_tts_router

    app.include_router(create_workspace_router(auth))
    app.include_router(create_providers_router(auth))
    app.include_router(create_projects_router(auth))
    app.include_router(create_prefs_router(auth))
    app.include_router(create_writing_router(auth))
    app.include_router(create_knowledge_router(auth))
    app.include_router(create_skills_router(auth))
    app.include_router(create_system_router(auth))
    app.include_router(create_agent_router(auth))
    app.include_router(create_agents_router(auth))
    app.include_router(create_jethub_router(auth))
    app.include_router(create_tts_router(auth))

    return app
