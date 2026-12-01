"""有声小说的 HTTP 接口。

路径与字段与 Dart 引擎逐字一致 —— 前端不区分后端实现。
"""

from __future__ import annotations

from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel

from ..project import store
from ..tts import ffmpeg, service, voices


class PreviewBody(BaseModel):
    text: str = ""
    voice: str = ""
    provider: str = ""
    model: str = ""
    speed: float = 1.0


class RunBody(BaseModel):
    force: bool = False


class ExportBody(BaseModel):
    format: str = "mp3"


class CastBody(BaseModel):
    cast: dict[str, Any] | None = None
    model_config = {"extra": "allow"}


class FfmpegBody(BaseModel):
    ffmpeg: str = ""
    ffprobe: str = ""
    ffplay: str = ""


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/tts/status")
    async def tts_status() -> dict[str, Any]:
        return service.status()

    @router.get("/v1/tts/voices")
    async def tts_voices() -> dict[str, Any]:
        return {"voices": voices.all_voices()}

    @router.get("/v1/tts/ffmpeg")
    async def get_ffmpeg() -> dict[str, Any]:
        return ffmpeg.locate()

    @router.post("/v1/tts/ffmpeg")
    async def set_ffmpeg(body: FfmpegBody) -> dict[str, Any]:
        ffmpeg.save_paths(body.ffmpeg, body.ffprobe, body.ffplay)
        return {"ok": True, "ffmpeg": ffmpeg.locate()}

    @router.get("/v1/projects/{pid}/tts/cast")
    async def get_cast(pid: str) -> dict[str, Any]:
        _require(pid)
        return {"cast": service.ensure_cast(pid), "voices": voices.all_voices()}

    @router.put("/v1/projects/{pid}/tts/cast")
    async def put_cast(pid: str, body: CastBody) -> dict[str, Any]:
        _require(pid)
        spec = body.cast if isinstance(body.cast, dict) else body.model_dump(exclude={"cast"})
        spec = {k: v for k, v in (spec or {}).items() if k != "model_config"}
        if not spec:
            raise HTTPException(status_code=400, detail="缺少 cast")
        voices.save_cast(pid, spec)
        return {"ok": True}

    @router.get("/v1/projects/{pid}/tts/voices")
    async def project_voices(pid: str) -> dict[str, Any]:
        _require(pid)
        cast = service.ensure_cast(pid)
        provider = str(cast.get("provider") or "")
        model = str(cast.get("model") or "")
        return {
            "voices": voices.all_voices(),
            "for_backend": voices.voices_for(provider, model),
            "backend": {"provider": provider, "model": model},
        }

    @router.post("/v1/projects/{pid}/tts/preview")
    async def tts_preview(pid: str, body: PreviewBody) -> dict[str, Any]:
        _require(pid)
        text = (body.text or "").strip()
        if not text:
            raise HTTPException(status_code=400, detail="试听文本为空")
        return await service.preview(
            pid, text=text[:300], voice=body.voice, provider=body.provider,
            model=body.model, speed=body.speed,
        )

    @router.get("/v1/projects/{pid}/tts/chapters/{cid}")
    async def get_chapter(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        _valid_cid(cid)
        return service.chapter_state(pid, cid)

    @router.delete("/v1/projects/{pid}/tts/chapters/{cid}")
    async def delete_chapter(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        _valid_cid(cid)
        service.delete_chapter(pid, cid)
        return {"ok": True}

    @router.get("/v1/projects/{pid}/tts/chapters/{cid}/script")
    async def get_script(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        _valid_cid(cid)
        return service.script(pid, cid)

    @router.post("/v1/projects/{pid}/tts/chapters/{cid}/run")
    async def run_chapter(pid: str, cid: str, body: RunBody | None = None) -> dict[str, Any]:
        _require(pid)
        _valid_cid(cid)
        return service.start_chapter(pid, cid, force=bool(body and body.force))

    @router.post("/v1/projects/{pid}/tts/chapters/{cid}/segments/{index}/run")
    async def run_segment(pid: str, cid: str, index: int) -> dict[str, Any]:
        _require(pid)
        _valid_cid(cid)
        return await service.run_segment(pid, cid, index)

    @router.post("/v1/projects/{pid}/tts/chapters/{cid}/export")
    async def export_chapter(pid: str, cid: str, body: ExportBody | None = None) -> dict[str, Any]:
        _require(pid)
        _valid_cid(cid)
        return await service.export_chapter(pid, cid, (body.format if body else "mp3") or "mp3")

    @router.post("/v1/projects/{pid}/tts/book/export")
    async def export_book(pid: str, body: ExportBody | None = None) -> dict[str, Any]:
        _require(pid)
        return await service.export_book(pid, (body.format if body else "mp3") or "mp3")

    return router


def _require(pid: str) -> None:
    if store.get(pid) is None:
        raise HTTPException(status_code=404, detail="项目不存在")


def _valid_cid(cid: str) -> None:
    import re

    if not re.match(r"^ch\d{3,}$", cid):
        raise HTTPException(status_code=400, detail=f"非法的章节 id: {cid}")
