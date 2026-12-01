"""项目与章节接口。一书一目录，读写都带 project_id。"""

from __future__ import annotations

import asyncio
import logging
import os
import time
from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from ..observability import trace as trace_mod
from ..project import absorb as absorb_mod
from ..project import chat as chat_mod
from ..project import health as health_mod
from ..project import impact as impact_mod
from ..project import jobs as jobs_mod
from ..project import context, facts as facts_mod, review as review_mod
from ..project import state as state_mod
from ..project import style as style_mod
from ..project import store

SUMMARY_MAX_CHARS = 6000
# 摘要 / 审阅都是「后台记账类」调用：模型卡住时宁可放弃这一轮，也不要让 HTTP
# 请求或流水线一直挂着。上游 read timeout 是 600s，太长了。
BOOKKEEPING_TIMEOUT = float(os.environ.get("SNEVOL_BOOKKEEPING_TIMEOUT", "180"))
log = logging.getLogger("snevol.summary")


class CreateProject(BaseModel):
    title: str
    premise: str = ""
    genre: str = ""


class UpdateProject(BaseModel):
    title: str | None = None
    premise: str | None = None
    logline: str | None = None
    genre: str | None = None
    target_words: int | None = None
    characters: list[dict[str, Any]] | None = None
    volumes: list[dict[str, Any]] | None = None
    debts: list[dict[str, Any]] | None = None


class ChapterPlan(BaseModel):
    """章节计划：场景、视角、欠账。缺了它，上下文只能靠猜。"""

    pov: str | None = None
    volume: int | None = None
    scenes: list[dict[str, Any]] | None = None
    debts: list[str] | None = None
    hooks: list[str] | None = None


class StyleBind(BaseModel):
    name: str


class RestoreReq(BaseModel):
    stamp: str


class DebtUpsert(BaseModel):
    id: str = ""
    name: str
    planted: str = ""
    due: str = ""
    resolved: str = ""
    note: str = ""


class ExportBody(BaseModel):
    format: str = "txt"


class FindBody(BaseModel):
    q: str
    limit: int = 80


class TransformBody(BaseModel):
    op: str
    find: str = ""
    replace: str = ""
    chapter_id: str = ""


class RenameReq(BaseModel):
    title: str


class CreateChapter(BaseModel):
    title: str = ""


class SaveChapter(BaseModel):
    content: str = Field(default="")


class ContextQuery(BaseModel):
    task: str = "auto"
    instruction: str = ""
    chapter_id: str = ""
    selection: str = ""


def _require(pid: str) -> store.Project:
    project = store.get(pid)
    if project is None:
        raise HTTPException(status_code=404, detail="项目不存在")
    return project


async def _summarize(pid: str, cid: str) -> None:
    """后台压缩本章为摘要。失败就保持原样，不能影响保存。"""
    try:
        text = store.read_chapter(pid, cid)
        if len(text) < 120:
            return
        prompt = (
            "把下面这一章压缩成不超过 80 字的摘要。只陈述发生了什么：谁做了什么、"
            "局面变成了什么样。不要评价、不要续写、不要补充原文没有的情节。\n\n"
            + text[:SUMMARY_MAX_CHARS]
        )
        out, _usage, _p, _m = await asyncio.wait_for(
            llm_router.complete(
                CompletionRequest(
                    messages=[Message.user(prompt)],
                    task="chapter.summary",
                    project_id=pid,
                    max_tokens=220,
                    temperature=0.2,
                    caps=["chat"],
                )
            ),
            timeout=BOOKKEEPING_TIMEOUT,
        )
        text = out.strip()
        # 实测有的网关会回「小」这种 1 个字的结果。宁可不更新，也不要拿它覆盖原摘要。
        if len(text) >= 8:
            store.set_summary(pid, cid, text)
        else:
            log.warning("摘要过短（%r），保留原摘要 project=%s chapter=%s",
                        text[:20], pid, cid)
    except Exception as exc:  # noqa: BLE001 - 摘要失败不允许冒泡，但必须留痕
        log.warning("摘要失败 project=%s chapter=%s: %s", pid, cid, exc)


async def _extract_facts(pid: str, cid: str) -> None:
    """正文落盘后抽事实。抽取用模型，比对用代码。"""
    try:
        project = store.get(pid)
        if project is None:
            return
        text = store.read_chapter(pid, cid)
        if len(text) < 200:
            return
        new_facts = await facts_mod.extract(project, cid, text)
        if not new_facts:
            return
        conflicts = facts_mod.violations_of(project, new_facts)
        # 重跑该章时整体替换，避免重复条目
        project.facts = [f for f in project.facts if f.chapter != cid]
        added, updated = facts_mod.merge(project, new_facts)
        store.save(project)
        if conflicts:
            log.warning("检测到 %d 处事实冲突（%s）：%s", len(conflicts), cid,
                        conflicts[0]["key"])
    except Exception as exc:  # noqa: BLE001
        log.warning("事实抽取失败 %s/%s: %s", pid, cid, exc)


async def _extract_state(pid: str, cid: str) -> None:
    try:
        project = store.get(pid)
        if project is None:
            return
        text = store.read_chapter(pid, cid)
        if len(text) < 200:
            return
        states = await state_mod.extract(project, cid, text)
        if not states:
            return
        state_mod.merge(project, cid, states)
        store.save(project)
    except Exception as exc:  # noqa: BLE001
        log.warning("状态抽取失败 %s/%s: %s", pid, cid, exc)


MAX_HITS_TOTAL = 50_000   # 全书搜索的硬上限：故意搜单字时也不至于把内存吃穿


def _find_sync(pid: str, q: str, limit: int) -> dict[str, Any]:
    """全书查找（同步实现，由 to_thread 调用）。

    `total` 是精确命中数；`truncated` 表示因为上限提前收手 ——
    不告诉前端「这是截断的」，用户会以为全书只有五万处。
    """
    project = store.get(pid)
    if project is None:
        raise HTTPException(status_code=404, detail="项目不存在")
    total = 0
    hits: list[dict[str, Any]] = []
    truncated = False
    for ch in project.chapters:
        text = store.read_chapter(pid, ch.id)
        start = 0
        while True:
            i = text.find(q, start)
            if i < 0:
                break
            total += 1
            if len(hits) < limit:
                s0 = max(0, i - 28)
                s1 = min(len(text), i + len(q) + 28)
                hits.append({
                    "chapter_id": ch.id,
                    "title": ch.display,
                    "offset": i,
                    "snippet": text[s0:s1].replace("\n", " "),
                })
            start = i + max(1, len(q))
            if total >= MAX_HITS_TOTAL:
                truncated = True
                break
        if truncated:
            break
    return {"ok": True, "total": total, "hits": hits, "truncated": truncated}


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/projects")
    async def list_projects() -> dict[str, Any]:
        return {"projects": [store.to_dict(p) for p in store.list_projects()]}

    @router.post("/v1/projects")
    async def create_project(body: CreateProject) -> dict[str, Any]:
        if not body.title.strip():
            raise HTTPException(status_code=400, detail="书名不能为空")
        project = store.create(body.title.strip(), body.premise.strip(), body.genre.strip())
        return {"ok": True, "project": store.to_dict(project)}

    @router.get("/v1/projects/{pid}")
    async def get_project(pid: str) -> dict[str, Any]:
        return {"project": store.to_dict(_require(pid))}

    @router.get("/v1/projects/{pid}/builtin")
    async def builtin_status(pid: str) -> dict[str, Any]:
        """固有知识库的体检：两篇文档在不在、十套规范装了几套、几套是开的。"""
        _require(pid)
        from ..project import builtin as builtin_mod

        return {"ok": True, "builtin": builtin_mod.stats(pid)}

    @router.post("/v1/projects/{pid}/builtin")
    async def builtin_repair(pid: str) -> dict[str, Any]:
        """补装/修复。老项目（固有知识库上线前建的）走这里，幂等。"""
        _require(pid)
        from ..project import builtin as builtin_mod

        # force：修复语义是「把缺的补回来」，已装但文件被删的包也要重装
        return {"ok": True, "builtin": builtin_mod.ensure(pid, force=True)}

    @router.put("/v1/projects/{pid}")
    async def update_project(pid: str, body: UpdateProject) -> dict[str, Any]:
        _require(pid)
        with store.transaction(pid) as project:
            if body.title is not None:
                project.title = body.title.strip()
            if body.premise is not None:
                project.premise = body.premise
            if body.logline is not None:
                project.logline = body.logline
            if body.genre is not None:
                project.genre = body.genre
            if body.target_words is not None:
                project.target_words = body.target_words
            if body.characters is not None:
                before_ids = {c.id for c in project.characters}
                project.characters = [store.Character.model_validate(c)
                                      for c in body.characters]
                # 删角色必须级联清理 cast，否则章节里留着已不存在的 id
                removed = before_ids - {c.id for c in project.characters}
                if removed:
                    for ch in project.chapters:
                        ch.cast = [x for x in ch.cast if x not in removed]
            if body.volumes is not None:
                project.volumes = [store.Volume.model_validate(v) for v in body.volumes]
            if body.debts is not None:
                project.debts = [store.Debt.model_validate(d) for d in body.debts]
            return {"ok": True, "project": store.to_dict(project)}

    @router.put("/v1/projects/{pid}/chapters/{cid}/plan")
    async def save_plan(pid: str, cid: str, body: ChapterPlan) -> dict[str, Any]:
        _require(pid)
        with store.transaction(pid) as project:
            ch = project.chapter(cid)
            if ch is None:
                raise HTTPException(status_code=404, detail="章节不存在")
            if body.pov is not None:
                ch.pov = body.pov
            if body.volume is not None:
                ch.volume = body.volume
            if body.scenes is not None:
                ch.scenes = [store.Scene.model_validate(s) for s in body.scenes]
            if body.debts is not None:
                ch.debts = body.debts
            if body.hooks is not None:
                ch.hooks = body.hooks
            return {"ok": True, "chapter": ch.model_dump()}

    @router.put("/v1/projects/{pid}/debts")
    async def upsert_debt(pid: str, body: DebtUpsert) -> dict[str, Any]:
        """埋设或回收一条伏笔。id 为空则新建。"""
        _require(pid)
        with store.transaction(pid) as project:
            did = body.id.strip()
            if did:
                existing = next((d for d in project.debts if d.id == did), None)
            else:
                did = store.next_id([d.id for d in project.debts], "d", width=3)
                existing = None
            if existing is None:
                project.debts.append(
                    store.Debt(id=did, name=body.name, planted=body.planted,
                               due=body.due, resolved=body.resolved, note=body.note)
                )
            else:
                existing.name = body.name or existing.name
                existing.planted = body.planted or existing.planted
                existing.due = body.due or existing.due
                existing.resolved = body.resolved or existing.resolved
                existing.note = body.note or existing.note
            return {"ok": True, "debt_id": did,
                    "open": sum(1 for d in project.debts if not d.resolved)}

    @router.get("/v1/projects/{pid}/chat")
    async def get_chat(pid: str) -> dict[str, Any]:
        """项目会话：重开这本书，之前的对话要还在。"""
        _require(pid)
        return chat_mod.to_dict(pid)

    @router.delete("/v1/projects/{pid}/chat")
    async def clear_chat(pid: str) -> dict[str, Any]:
        _require(pid)
        chat_mod.clear(pid)
        return {"ok": True}

    @router.delete("/v1/projects/{pid}/chat/{turn_id}")
    async def delete_turn(pid: str, turn_id: str) -> dict[str, Any]:
        _require(pid)
        if not chat_mod.delete_turn(pid, turn_id):
            raise HTTPException(status_code=404, detail="这一轮不存在")
        return {"ok": True}

    @router.post("/v1/projects/{pid}/export")
    async def export_book(pid: str, body: ExportBody = ExportBody()) -> dict[str, Any]:
        """导出成 TXT 或 EPUB（带章节）。落在 <书>/exports/ 下。"""
        from ..project import export as project_export

        project = _require(pid)
        fmt = (body.format or "txt").lower()
        try:
            path = await asyncio.to_thread(project_export.export_book, project, pid, fmt)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "ok": True,
            "path": str(path),
            "format": fmt,
            "chapters": len(project.chapters),
        }

    @router.post("/v1/projects/{pid}/chapters")
    async def add_chapter(pid: str, body: CreateChapter) -> dict[str, Any]:
        _require(pid)
        ch = store.add_chapter(pid, body.title.strip())
        return {"ok": True, "chapter": ch.model_dump()}

    @router.post("/v1/projects/{pid}/find")
    async def find_in_book(pid: str, body: FindBody) -> dict[str, Any]:
        _require(pid)
        q = (body.q or "").strip()
        if not q:
            return {"ok": True, "total": 0, "hits": []}
        # 全书扫描是纯 CPU + 磁盘活（34 章 × 1.5MB 就是 50MB 读一遍）。
        # 直接在协程里跑会把事件循环整个占住：同一时刻的 /health、SSE 心跳、
        # 别的用户的保存全部停摆。丢线程池里跑，循环继续转。
        return await asyncio.to_thread(_find_sync, pid, q, body.limit)

    @router.post("/v1/projects/{pid}/transform")
    async def transform_project(pid: str, body: TransformBody) -> dict[str, Any]:
        _require(pid)

        def _indent(text: str):
            lines = []
            n = 0
            for line in text.split("\n"):
                if not line.strip() or line.startswith("\u3000\u3000"):
                    lines.append(line)
                    continue
                lines.append("\u3000\u3000" + line)
                n += 1
            return "\n".join(lines), n

        if body.op == "indent":
            fn = _indent
        elif body.op == "replace":
            if not body.find:
                raise HTTPException(status_code=400, detail="查找内容为空")
            fn = lambda t: (t.replace(body.find, body.replace),
                            t.count(body.find))
        else:
            raise HTTPException(status_code=400, detail=f"未知操作：{body.op}")

        try:
            if body.chapter_id:
                text = await asyncio.to_thread(store.read_chapter, pid, body.chapter_id)
                new_text, changed = await asyncio.to_thread(fn, text)
                if changed:
                    await asyncio.to_thread(store.write_chapter, pid, body.chapter_id,
                                            new_text)
                return {"ok": True, "hits": changed, "chapters": 1 if changed else 0}
            # 整本替换是 O(全书字数) 的正则/字符串操作，必须离开事件循环
            return {"ok": True, **await asyncio.to_thread(store.transform_chapters, pid, fn)}
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="项目或章节不存在") from exc

    @router.get("/v1/projects/{pid}/context")
    async def context_usage(pid: str, model: str = "") -> dict[str, Any]:
        _require(pid)
        from ..agent.runner import context_snapshot, _resolve_model
        try:
            _spec, _model, _key = _resolve_model(model) if model else (None, None, None)
        except Exception:
            _model = None
        if _model is None:
            # 没指定就用第一个可用模型的上限，至少让比例是活的
            from ..llm.registry import registry
            for spec in registry.all():
                if spec.models:
                    _model = spec.models[0]
                    break
        if _model is None:
            raise HTTPException(status_code=400, detail="没有可用模型")
        from ..store import prefs as _prefs
        win = _prefs.window_for(model, int(getattr(_model, "ctx_in", 0) or 0)) if model else 0
        return {"ok": True, **context_snapshot(pid, _model, win)}

    @router.post("/v1/projects/{pid}/rename")
    async def rename_project(pid: str, body: RenameReq) -> dict[str, Any]:
        _require(pid)
        try:
            project = store.rename_project(pid, body.title)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="项目不存在") from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": True, "project": project.model_dump()}

    @router.delete("/v1/projects/{pid}/chapters/{cid}")
    async def delete_chapter(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        try:
            ok = store.delete_chapter(pid, cid)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="项目不存在") from exc
        if not ok:
            raise HTTPException(status_code=404, detail="章节不存在")
        return {"ok": True}

    @router.get("/v1/projects/{pid}/chapters/{cid}")
    async def read_chapter(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        try:
            text = store.read_chapter(pid, cid)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"chapter_id": cid, "content": text}

    @router.put("/v1/projects/{pid}/chapters/{cid}")
    async def save_chapter(pid: str, cid: str, body: SaveChapter) -> dict[str, Any]:
        _require(pid)
        try:
            ch = store.write_chapter(pid, cid, body.content)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        # 统一回落：梗概、登场名单、角色状态、客观事实。
        # 走后台任务池而不是裸 create_task：同一个 key 只留最新一份，
        # 连按保存不会叠出 N 路 LLM；全局还有并发上限，不会把上游打成 429。
        if ch.words >= 200 and ch.content_hash != ch.absorbed_hash:
            jobs_mod.submit(f"absorb:{pid}:{cid}",
                            lambda: absorb_mod.absorb(pid, cid))
        elif ch.words >= 120 and not ch.summary:
            jobs_mod.submit(f"summary:{pid}:{cid}",
                            lambda: _summarize(pid, cid), replace=False)
        return {"ok": True, "chapter": ch.model_dump()}

    @router.post("/v1/projects/{pid}/chapters/{cid}/summary")
    async def refresh_summary(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        await _summarize(pid, cid)
        project = _require(pid)
        ch = project.chapter(cid)
        return {"ok": True, "summary": ch.summary if ch else ""}

    @router.post("/v1/projects/{pid}/context")
    async def preview_context(pid: str, body: ContextQuery) -> dict[str, Any]:
        project = _require(pid)
        pack = await asyncio.to_thread(
            context.assemble, project,
            task=body.task,
            instruction=body.instruction,
            chapter_id=body.chapter_id,
            selection=body.selection,
        )
        return {
            "task": pack.task,
            "total_chars": pack.total_chars,
            "blocks": pack.manifest(),
            "system": pack.system,
            "user": pack.user,
        }

    @router.get("/v1/projects/{pid}/facts")
    async def list_facts(pid: str) -> dict[str, Any]:
        project = _require(pid)
        return {
            "facts": [f.model_dump() for f in project.facts],
            "violations": facts_mod.all_violations(project),
        }

    @router.post("/v1/projects/{pid}/chapters/{cid}/facts")
    async def extract_facts(pid: str, cid: str) -> dict[str, Any]:
        """手动抽一章的事实（补跑历史章节用）。"""
        project = _require(pid)
        if project.chapter(cid) is None:
            raise HTTPException(status_code=404, detail="章节不存在")
        await _extract_facts(pid, cid)
        project = _require(pid)
        return {
            "ok": True,
            "facts": [f.model_dump() for f in project.facts if f.chapter == cid],
            "violations": facts_mod.all_violations(project),
        }

    @router.get("/v1/projects/{pid}/violations")
    async def list_violations(pid: str) -> dict[str, Any]:
        project = _require(pid)
        return {"violations": facts_mod.all_violations(project)}

    @router.post("/v1/projects/{pid}/chapters/{cid}/absorb")
    async def absorb_chapter(pid: str, cid: str) -> dict[str, Any]:
        """手动跑一次记忆回落（补跑历史章节用）。"""
        _require(pid)
        if not store.chapter_path(pid, cid).exists():
            raise HTTPException(status_code=404, detail="章节不存在")
        return await absorb_mod.absorb(pid, cid)

    @router.post("/v1/projects/{pid}/chapters/{cid}/state")
    async def extract_state(pid: str, cid: str) -> dict[str, Any]:
        project = _require(pid)
        if project.chapter(cid) is None:
            raise HTTPException(status_code=404, detail="章节不存在")
        await _extract_state(pid, cid)
        project = _require(pid)
        return {
            "ok": True,
            "states": [x.model_dump() for x in project.states if x.chapter == cid],
        }

    @router.get("/v1/projects/{pid}/states")
    async def list_states(pid: str, character: str = "") -> dict[str, Any]:
        project = _require(pid)
        items = project.states
        if character:
            items = [x for x in items if x.character == character]
        return {"states": [x.model_dump() for x in items]}

    @router.post("/v1/projects/{pid}/chapters/{cid}/review")
    async def review_chapter(pid: str, cid: str) -> dict[str, Any]:
        project = _require(pid)
        if project.chapter(cid) is None:
            raise HTTPException(status_code=404, detail="章节不存在")
        text = store.read_chapter(pid, cid)
        if len(text) < 200:
            raise HTTPException(status_code=400, detail="正文太短，无法审阅")
        return await review_mod.review(project, cid, text)

    @router.get("/v1/projects/{pid}/chapters/{cid}/snapshots")
    async def list_snapshots(pid: str, cid: str) -> dict[str, Any]:
        _require(pid)
        return {"snapshots": store.list_snapshots(pid, cid)}

    @router.post("/v1/projects/{pid}/chapters/{cid}/restore")
    async def restore_chapter(pid: str, cid: str, body: RestoreReq) -> dict[str, Any]:
        """回滚到某个快照。当前内容会先被快照，回滚本身可撤销。"""
        _require(pid)
        try:
            ok = store.restore(pid, cid, body.stamp)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if not ok:
            raise HTTPException(status_code=404, detail="快照不存在")
        project = _require(pid)
        ch = project.chapter(cid)
        return {"ok": True, "chapter": ch.model_dump() if ch else None}

    @router.post("/v1/projects/{pid}/style/analyze")
    async def analyze_style(pid: str) -> dict[str, Any]:
        """从本书正文提炼文风档案，存到全局 profiles 里供其他书复用。"""
        project = _require(pid)
        prof = await asyncio.to_thread(style_mod.analyze_project, project)
        if prof.sentences < 20:
            raise HTTPException(status_code=400, detail="正文太少，统计不出文风")
        path = style_mod.save(prof)
        with store.transaction(pid) as p2:
            p2.style_profile = prof.name
        return {"ok": True, "profile": prof.__dict__, "saved": path.name}

    @router.get("/v1/profiles")
    async def list_profiles() -> dict[str, Any]:
        return {"profiles": style_mod.all_profiles()}

    @router.put("/v1/projects/{pid}/style")
    async def bind_style(pid: str, body: StyleBind) -> dict[str, Any]:
        """把某个文风档案绑到项目上。"""
        _require(pid)
        prof = style_mod.load(body.name)
        if prof is None:
            raise HTTPException(status_code=404, detail=f"没有这个文风档案：{body.name}")
        with store.transaction(pid) as p2:
            p2.style_profile = body.name
        return {"ok": True, "name": body.name,
                "anchor": prof.prompt_block()}

    @router.get("/v1/projects/{pid}/chapters/{cid}/impact")
    async def chapter_impact(pid: str, cid: str) -> dict[str, Any]:
        """改这一章会影响哪里：共用事实键、伏笔、正文里复述过的后续章节。"""
        project = _require(pid)
        if project.chapter(cid) is None:
            raise HTTPException(status_code=404, detail="章节不存在")
        out = await asyncio.to_thread(impact_mod.analyze, project, cid)
        data = out.to_dict()
        data["project_id"] = pid
        return data

    @router.get("/v1/projects/{pid}/health")
    async def project_health(pid: str) -> dict[str, Any]:
        """结构体检：对话辨识度、伏笔节奏、场景重复、章节长短。"""
        project = _require(pid)
        # 体检要逐章读正文算句长/对话比，属于重 CPU 活
        report = await asyncio.to_thread(health_mod.diagnose, project)
        return {
            "project_id": pid,
            "stats": report.stats,
            "findings": [f.__dict__ for f in report.findings],
            "hard": len(report.hard),
        }

    @router.get("/v1/projects/{pid}/traces")
    async def list_traces(pid: str, limit: int = 30) -> dict[str, Any]:
        _require(pid)
        return {"project_id": pid,
                "runs": trace_mod.list_runs(store.PROJECTS_DIR / pid, limit)}

    @router.get("/v1/projects/{pid}/traces/{run_id}")
    async def read_trace(pid: str, run_id: str) -> dict[str, Any]:
        _require(pid)
        events = trace_mod.read_run(store.PROJECTS_DIR / pid, run_id)
        if not events:
            raise HTTPException(status_code=404, detail="轨迹不存在")
        return {"project_id": pid, "run": run_id, "events": events}

    @router.get("/v1/tasks")
    async def list_tasks() -> dict[str, Any]:
        return {"tasks": list(context.task_prompts().keys())}

    return router
