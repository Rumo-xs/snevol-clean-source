"""技能包接口：安装 / 开关 / 读文件。

安装只接受「本机路径」，不做表单上传：引擎和界面在同一台机器上，
路径比 multipart 少一层临时文件，也更容易复现用户到底装的是哪个目录。
"""

from __future__ import annotations

from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel

from ..project import store
from ..skills import prompt as skill_prompt
from ..skills import store as sk_store
from ..skills.frontmatter import SkillError


class InstallReq(BaseModel):
    path: str = ""
    content: str = ""          # 从粘贴的 SKILL.md 新建
    auto_load: bool = False


class Flags(BaseModel):
    enabled: bool | None = None
    auto_load: bool | None = None


def _require(pid: str) -> store.Project:
    project = store.get(pid)
    if project is None:
        raise HTTPException(status_code=404, detail="项目不存在")
    return project


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/projects/{pid}/skills")
    async def list_skills(pid: str) -> dict[str, Any]:
        _require(pid)
        return {
            "skills": [sk_store.to_dict(pid, s) for s in sk_store.list_skills(pid)],
            "stats": skill_prompt.stats(pid),
        }

    @router.post("/v1/projects/{pid}/skills/import")
    async def install(pid: str, body: InstallReq) -> dict[str, Any]:
        _require(pid)
        try:
            if body.content.strip():
                meta = sk_store.install_text(pid, body.content, auto_load=body.auto_load)
            elif body.path.strip():
                meta = sk_store.install(pid, body.path.strip().strip('"'),
                                        auto_load=body.auto_load)
            else:
                raise HTTPException(status_code=400, detail="要么给路径，要么给 SKILL.md 内容")
        except SkillError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except OSError as exc:
            raise HTTPException(status_code=400, detail=f"读取失败：{exc}") from exc
        return {"ok": True, "skill": sk_store.to_dict(pid, meta)}

    @router.get("/v1/projects/{pid}/skills/{slug}")
    async def read_skill(pid: str, slug: str) -> dict[str, Any]:
        _require(pid)
        meta = sk_store.get(pid, slug)
        if meta is None:
            raise HTTPException(status_code=404, detail="技能不存在")
        fm, body = sk_store.body(pid, slug)
        return {
            "skill": sk_store.to_dict(pid, meta),
            "frontmatter": fm,
            "body": body,
            "files": sk_store.tree(pid, slug),
        }

    @router.get("/v1/projects/{pid}/skills/{slug}/file")
    async def read_file(pid: str, slug: str, path: str) -> dict[str, Any]:
        _require(pid)
        if sk_store.get(pid, slug) is None:
            raise HTTPException(status_code=404, detail="技能不存在")
        try:
            return {"path": path, "content": sk_store.read_file(pid, slug, path)}
        except SkillError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @router.put("/v1/projects/{pid}/skills/{slug}")
    async def set_flags(pid: str, slug: str, body: Flags) -> dict[str, Any]:
        _require(pid)
        try:
            meta = sk_store.set_flags(pid, slug, enabled=body.enabled,
                                      auto_load=body.auto_load)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="技能不存在") from exc
        return {"ok": True, "skill": sk_store.to_dict(pid, meta)}

    @router.post("/v1/projects/{pid}/skills/{slug}/reload")
    async def reload_skill(pid: str, slug: str) -> dict[str, Any]:
        _require(pid)
        try:
            meta = sk_store.reload(pid, slug)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="技能不存在") from exc
        except SkillError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": True, "skill": sk_store.to_dict(pid, meta)}

    @router.delete("/v1/projects/{pid}/skills/{slug}")
    async def delete_skill(pid: str, slug: str) -> dict[str, Any]:
        _require(pid)
        if not sk_store.delete(pid, slug):
            raise HTTPException(status_code=404, detail="技能不存在")
        return {"ok": True, "stats": skill_prompt.stats(pid)}

    @router.get("/v1/projects/{pid}/skills-preview")
    async def preview(pid: str, instruction: str = "", task: str = "write") -> dict[str, Any]:
        """这次会加载哪些技能、占多少字。调 prompt 时先看这一屏。"""
        _require(pid)
        chosen = skill_prompt.pick(pid, instruction=instruction, task=task)
        addon = skill_prompt.system_addon(pid, instruction=instruction, task=task)
        return {
            "picked": [{"slug": s.slug, "name": s.name, "auto_load": s.auto_load}
                       for s in chosen],
            "index": skill_prompt.index_block(pid),
            "addon_chars": len(addon),
            "addon": addon,
        }

    return router
