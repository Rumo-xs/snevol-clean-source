"""导入 / 改写 / 续写的接口。"""

from __future__ import annotations

from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from ..project import store
from ..writing import continuation, import_book, rewrite
from ..writing import spans as spans_mod


class ImportPreviewReq(BaseModel):
    path: str


class ImportCommitReq(BaseModel):
    path: str
    title: str = ""


class RewriteReq(BaseModel):
    span_ids: list[str]
    level: str = "rewrite"
    model: str = ""


class ApplyReq(BaseModel):
    revision: str
    span_ids: list[str] | None = None


class BibleReq(BaseModel):
    limit: int = 5
    model: str = ""


class PlanReq(BaseModel):
    count: int = 4
    model: str = ""


class WriteReq(BaseModel):
    item: dict[str, Any] = Field(default_factory=dict)
    model: str = ""
    target_chars: int = 2600


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.post("/v1/import/preview")
    async def preview(body: ImportPreviewReq) -> dict[str, Any]:
        try:
            return import_book.preview(body.path)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @router.post("/v1/import/commit")
    async def commit(body: ImportCommitReq) -> dict[str, Any]:
        try:
            return import_book.commit(body.path, body.title)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @router.get("/v1/projects/{pid}/chapters/{cid}/spans")
    async def list_spans(pid: str, cid: str) -> dict[str, Any]:
        try:
            text = store.read_chapter(pid, cid)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="章节不存在") from exc
        return {"ok": True, "spans": spans_mod.split_spans(text)}

    @router.post("/v1/projects/{pid}/chapters/{cid}/rewrite")
    async def make_rewrite(pid: str, cid: str, body: RewriteReq) -> dict[str, Any]:
        try:
            return await rewrite.generate(pid, cid, body.span_ids, body.level, body.model)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @router.post("/v1/projects/{pid}/chapters/{cid}/apply")
    async def apply_rewrite(pid: str, cid: str, body: ApplyReq) -> dict[str, Any]:
        try:
            return rewrite.apply(pid, cid, body.revision, body.span_ids)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @router.get("/v1/projects/{pid}/bible")
    async def bible_status(pid: str) -> dict[str, Any]:
        project = store.get(pid)
        if project is None:
            raise HTTPException(status_code=404, detail="项目不存在")
        done = sum(1 for c in project.chapters if c.summary)
        have = {f.chapter for f in project.facts} | set(project.facts_tried)
        factless = sum(1 for c in project.chapters if c.id not in have)
        return {"ok": True, "total": len(project.chapters), "done": done,
                "factless": factless,
                "characters": len(project.characters),
                "debts": len(project.debts), "facts": len(project.facts)}

    @router.post("/v1/projects/{pid}/bible/build")
    async def build_bible(pid: str, body: BibleReq) -> dict[str, Any]:
        from ..project import absorb

        project = store.get(pid)
        if project is None:
            raise HTTPException(status_code=404, detail="项目不存在")
        ordered = project.ordered()
        todo = [c for c in ordered if not c.summary][: max(1, body.limit)]
        # 摘要做完了但一条事实都没有的章，还得再抽一遍。
        # 之前事实抽取被推理链吃光预算、静默返回空数组，那些章摘要正常、
        # 事实永远是 0 —— 只按「有没有摘要」判完成，这批章就再也补不上了。
        if not todo:
            have = {f.chapter for f in project.facts} | set(project.facts_tried)
            todo = [c for c in ordered if c.id not in have][: max(1, body.limit)]
        errors: list[str] = []
        for ch in todo:
            try:
                got = await absorb.absorb(pid, ch.id, body.model)
                for k in ("fact_error", "state_error", "digest_error"):
                    if got.get(k):
                        errors.append(f"{ch.id} {k}: {got[k]}"[:160])
            except Exception as exc:  # noqa: BLE001 - 单章失败不阻断整批
                errors.append(f"{ch.id}: {exc}"[:160])
        project = store.get(pid) or project
        remaining = sum(1 for c in project.chapters if not c.summary)
        tried = {f.chapter for f in project.facts} | set(project.facts_tried)
        factless = sum(1 for c in project.chapters if c.id not in tried)
        return {"ok": True, "done": len(todo) - len(errors),
                "remaining": remaining, "factless": factless,
                "errors": errors[:3],
                "characters": len(project.characters),
                "debts": len(project.debts),
                "facts": len(project.facts)}

    @router.post("/v1/projects/{pid}/continue/plan")
    async def plan(pid: str, body: PlanReq) -> dict[str, Any]:
        try:
            return await continuation.plan(pid, body.count, body.model)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @router.post("/v1/projects/{pid}/continue/write")
    async def write(pid: str, body: WriteReq) -> dict[str, Any]:
        try:
            return await continuation.write(pid, body.item, body.model, body.target_chars)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    return router
