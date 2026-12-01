"""工作区文件接口：让前端能真正读写磁盘上的稿件。

所有路径都限制在 <SNEVOL_HOME>/workspace 之内，越界一律 400。
"""

from __future__ import annotations

from datetime import datetime
from pathlib import Path
from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel

from ..paths import HOME_DIR
from .. import textio

MAX_BYTES = 4 * 1024 * 1024
TEXT_SUFFIXES = {".md", ".txt", ".json"}


def workspace_root() -> Path:
    root = HOME_DIR / "workspace"
    root.mkdir(parents=True, exist_ok=True)
    return root.resolve()


def safe_path(rel: str) -> Path:
    root = workspace_root()
    candidate = (root / rel).resolve()
    if candidate != root and root not in candidate.parents:
        raise HTTPException(status_code=400, detail="路径越界")
    return candidate


class FileWrite(BaseModel):
    path: str
    content: str


class FileCreate(BaseModel):
    path: str
    content: str = ""


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/workspace/tree")
    async def tree() -> dict[str, Any]:
        root = workspace_root()
        entries: list[dict[str, Any]] = []
        for path in sorted(root.rglob("*")):
            if not path.is_file() or path.suffix.lower() not in TEXT_SUFFIXES:
                continue
            if any(part.startswith(".") for part in path.relative_to(root).parts):
                continue
            stat = path.stat()
            entries.append({
                "path": path.relative_to(root).as_posix(),
                "name": path.name,
                "size": stat.st_size,
                "mtime": datetime.fromtimestamp(stat.st_mtime).isoformat(timespec="seconds"),
            })
        return {"root": str(root), "entries": entries}

    @router.get("/v1/workspace/file")
    async def read_file(path: str) -> dict[str, Any]:
        target = safe_path(path)
        if not target.is_file():
            raise HTTPException(status_code=404, detail="文件不存在")
        if target.stat().st_size > MAX_BYTES:
            raise HTTPException(status_code=413, detail="文件过大")
        return {"path": path, "content": textio.read_text(target)}

    @router.put("/v1/workspace/file")
    async def write_file(body: FileWrite) -> dict[str, Any]:
        target = safe_path(body.path)
        if len(body.content.encode("utf-8")) > MAX_BYTES:
            raise HTTPException(status_code=413, detail="内容过大")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(body.content, encoding="utf-8", newline="\n")
        return {"ok": True, "path": body.path, "bytes": target.stat().st_size}

    @router.post("/v1/workspace/file")
    async def create_file(body: FileCreate) -> dict[str, Any]:
        target = safe_path(body.path)
        if target.exists():
            raise HTTPException(status_code=409, detail="文件已存在")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(body.content, encoding="utf-8", newline="\n")
        return {"ok": True, "path": body.path}

    @router.post("/v1/workspace/mkdir")
    async def make_dir(body: FileCreate) -> dict[str, Any]:
        target = safe_path(body.path)
        target.mkdir(parents=True, exist_ok=True)
        return {"ok": True, "path": body.path}

    return router
