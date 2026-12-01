"""知识库接口。所有路由都带 project_id —— 资料跟书走，不跟用户走。"""

from __future__ import annotations

from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from ..knowledge import index as kb_index
from ..knowledge import inject as kb_inject
from ..knowledge import store as kb_store
from ..knowledge.extract import ExtractError
from ..project import store
from ..project.context import est_tokens

MAX_IMPORT = 20


class NewDoc(BaseModel):
    title: str = ""
    content: str = ""
    kind: str = "doc"
    scope: str = "global"
    scope_ref: str = ""
    group: str = ""
    tags: list[str] = Field(default_factory=list)
    always: bool = False


class ImportReq(BaseModel):
    paths: list[str] = Field(default_factory=list)
    scope: str = "global"
    scope_ref: str = ""
    always: bool = False
    kind: str = "doc"


class PatchDoc(BaseModel):
    title: str | None = None
    content: str | None = None
    kind: str | None = None
    scope: str | None = None
    scope_ref: str | None = None
    group: str | None = None
    tags: list[str] | None = None
    enabled: bool | None = None
    always: bool | None = None
    note: str | None = None


class GroupCreate(BaseModel):
    name: str = ""


class GroupRename(BaseModel):
    name: str = ""
    new_name: str = ""


class GroupAssign(BaseModel):
    ids: list[str] = Field(default_factory=list)
    group: str = ""


class SearchReq(BaseModel):
    query: str
    top_k: int = 6
    chapter_id: str = ""
    include_disabled: bool = False


def _require(pid: str) -> store.Project:
    project = store.get(pid)
    if project is None:
        raise HTTPException(status_code=404, detail="项目不存在")
    return project


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/projects/{pid}/knowledge")
    async def list_docs(pid: str) -> dict[str, Any]:
        _require(pid)
        docs = kb_store.list_docs(pid)
        return {
            "docs": [kb_store.to_dict(pid, d) for d in docs],
            "stats": kb_store.stats(pid),
        }

    @router.post("/v1/projects/{pid}/knowledge")
    async def create_doc(pid: str, body: NewDoc) -> dict[str, Any]:
        _require(pid)
        try:
            doc = kb_store.create_text(
                pid, title=body.title, content=body.content, kind=body.kind,
                scope=body.scope, scope_ref=body.scope_ref, group=body.group,
                tags=body.tags, always=body.always, source="paste",
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        kb_index.invalidate(pid)
        return {"ok": True, "doc": kb_store.to_dict(pid, doc)}

    @router.post("/v1/projects/{pid}/knowledge/import")
    async def import_docs(pid: str, body: ImportReq) -> dict[str, Any]:
        """按路径导入。逐个返回结果：一个失败不能拖垮整批。"""
        _require(pid)
        paths = [p.strip().strip('"') for p in body.paths if p.strip()][:MAX_IMPORT]
        if not paths:
            raise HTTPException(status_code=400, detail="没有给路径")
        results: list[dict[str, Any]] = []
        for path in paths:
            try:
                doc = kb_store.import_file(
                    pid, path, scope=body.scope, scope_ref=body.scope_ref,
                    always=body.always, kind=body.kind,
                )
                results.append({"path": path, "ok": True,
                                "doc": kb_store.to_dict(pid, doc)})
            except (ExtractError, ValueError, OSError) as exc:
                results.append({"path": path, "ok": False, "error": str(exc)})
        kb_index.invalidate(pid)
        return {
            "ok": all(r["ok"] for r in results),
            "results": results,
            "stats": kb_store.stats(pid),
        }

    # ---- 分组。**必须注册在 /knowledge/{kid} 之前**：FastAPI 按注册顺序匹配，
    # 放在后面的话 "groups" 会被动态段当成一篇资料的 id 吃掉。
    @router.get("/v1/projects/{pid}/knowledge/groups")
    async def list_groups(pid: str) -> dict[str, Any]:
        _require(pid)
        docs = kb_store.list_docs(pid)
        counts: dict[str, int] = {}
        for d in docs:
            if d.group:
                counts[d.group] = counts.get(d.group, 0) + 1
        names = list(kb_store.group_list(pid))
        # 文档里有、名单里没有的组（别处写进来 / 老数据）也要露面
        for g in counts:
            if g not in names:
                names.append(g)
        return {"ok": True, "groups": names, "counts": counts,
                "ungrouped": sum(1 for d in docs if not d.group)}

    @router.post("/v1/projects/{pid}/knowledge/groups")
    async def create_group(pid: str, body: GroupCreate) -> dict[str, Any]:
        _require(pid)
        return {"ok": True, "groups": kb_store.create_group(pid, body.name)}

    @router.post("/v1/projects/{pid}/knowledge/groups/rename")
    async def rename_group(pid: str, body: GroupRename) -> dict[str, Any]:
        _require(pid)
        moved = kb_store.rename_group(pid, body.name, body.new_name)
        return {"ok": True, "moved": moved, "groups": kb_store.group_list(pid)}

    @router.post("/v1/projects/{pid}/knowledge/groups/assign")
    async def assign_group(pid: str, body: GroupAssign) -> dict[str, Any]:
        _require(pid)
        moved = kb_store.assign_group(pid, body.ids, body.group)
        return {"ok": True, "moved": moved, "groups": kb_store.group_list(pid)}

    @router.delete("/v1/projects/{pid}/knowledge/groups/{name}")
    async def dissolve_group(pid: str, name: str) -> dict[str, Any]:
        _require(pid)
        moved = kb_store.dissolve_group(pid, name)
        return {"ok": True, "moved": moved, "groups": kb_store.group_list(pid)}

    @router.get("/v1/projects/{pid}/knowledge/{kid}")
    async def read_doc(pid: str, kid: str, chunks: bool = False) -> dict[str, Any]:
        _require(pid)
        doc = kb_store.get_doc(pid, kid)
        if doc is None:
            raise HTTPException(status_code=404, detail="资料不存在")
        out: dict[str, Any] = {
            "doc": kb_store.to_dict(pid, doc),
            "content": kb_store.read_text(pid, kid),
        }
        if chunks:
            out["chunks"] = [
                {"idx": c.idx, "heading": c.heading, "chars": c.chars,
                 "text": c.text[:400]}
                for c in kb_index.chunks_of(pid, kid)
            ]
        return out

    @router.put("/v1/projects/{pid}/knowledge/{kid}")
    async def update_doc(pid: str, kid: str, body: PatchDoc) -> dict[str, Any]:
        _require(pid)
        try:
            doc = kb_store.update_doc(pid, kid, body.model_dump(exclude_none=True))
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="资料不存在") from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        kb_index.invalidate(pid)
        return {"ok": True, "doc": kb_store.to_dict(pid, doc)}

    @router.delete("/v1/projects/{pid}/knowledge/{kid}")
    async def delete_doc(pid: str, kid: str) -> dict[str, Any]:
        _require(pid)
        if not kb_store.delete_doc(pid, kid):
            raise HTTPException(status_code=404, detail="资料不存在")
        kb_index.invalidate(pid)
        return {"ok": True, "stats": kb_store.stats(pid)}

    @router.post("/v1/projects/{pid}/knowledge/search")
    async def search(pid: str, body: SearchReq) -> dict[str, Any]:
        """检索测试口。写正文时用的是同一个检索器，这里看到什么，模型就看到什么。"""
        project = _require(pid)
        if not body.query.strip():
            raise HTTPException(status_code=400, detail="检索词为空")
        chapter = project.chapter(body.chapter_id) if body.chapter_id else None
        allowed = None
        if chapter is not None and not body.include_disabled:
            allowed = kb_inject.allowed_ids(project, chapter)
        hits = kb_index.search(
            pid, body.query, allowed=allowed,
            top_k=min(max(body.top_k, 1), 20),
            per_doc=3, include_disabled=body.include_disabled,
        )
        return {
            "query": body.query,
            "chapter_id": body.chapter_id,
            "hits": [h.to_dict() for h in hits],
            "scoped": allowed is not None,
        }

    @router.post("/v1/projects/{pid}/knowledge/rebuild")
    async def rebuild(pid: str) -> dict[str, Any]:
        """重算块数并清缓存。改了分块逻辑或手改了 text 文件后用。"""
        _require(pid)
        kb_index.invalidate(pid)
        return {"ok": True, "stats": kb_store.rebuild(pid)}

    # 路径刻意避开 /knowledge/{kid}：动态段会把 "preview" 当成 id 吃掉
    @router.get("/v1/projects/{pid}/knowledge-block")
    async def preview_block(pid: str, instruction: str = "", chapter_id: str = "") -> dict[str, Any]:
        """看看这一章实际会喂进去哪些资料。调试上下文时最有用的一屏。"""
        project = _require(pid)
        text, meta = kb_inject.build_block(
            project, task="write", instruction=instruction,
            chapter_id=chapter_id, budget_tokens=kb_inject.DEFAULT_BUDGET,
        )
        return {"text": text, "hits": meta, "chars": len(text),
                "tokens": est_tokens(text)}

    return router
