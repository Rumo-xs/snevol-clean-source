"""把知识库接进上下文。

三条规矩，缺一条这块就会变成噪声源：
1. **作用域先过滤**：写第一卷时不喂第三卷的设定，否则等于提前剧透。
2. **预算硬顶**：资料永远挤不掉正文与最近章节。默认 560 token，约占装配总量 15%。
3. **标明性质**：资料是「依据」，不是「已发生的情节」。不写这句，模型会把设定
   当回忆复述进正文，读者会看到一段没人推动的说明文。

常驻（always）文档不走检索，直接进块——世界观铁律那种东西每次都得在。
"""

from __future__ import annotations

from ..project.store import Project
from . import index, store
from .model import KDoc

DEFAULT_BUDGET = 560
ALWAYS_SHARE = 0.45          # 常驻文档最多吃掉预算的 45%，其余留给检索命中

PREAMBLE = (
    "以下是用户为本项目提供的设定资料，供你核对事实与保持设定一致。\n"
    "它们是依据，不是已经发生的情节：不要整段照抄，不要让角色直接念出资料里的句子，"
    "也不要因为资料里写了某件事就当作前文已经交代过。"
)


def _est(text: str) -> int:
    # 与 context.est_tokens 同一口径；延迟导入避免循环依赖
    from ..project.context import est_tokens

    return est_tokens(text)


def present_ids(project: Project, chapter) -> set[str]:
    ids: set[str] = set()
    if chapter is None:
        return ids
    for sc in chapter.scenes:
        ids.update(sc.present)
    if chapter.pov:
        ids.add(chapter.pov)
    return ids


def allowed_ids(project: Project, chapter) -> set[str]:
    """按作用域算出这次能看见哪些资料。"""
    docs = [d for d in store.list_docs(project.id) if d.enabled]
    if not docs:
        return set()

    ids = present_ids(project, chapter)
    names = {c.name for c in project.characters if c.id in ids}
    out: set[str] = set()
    for d in docs:
        ref = d.scope_ref.strip()
        if d.scope == "global":
            out.add(d.id)
        elif not ref:
            # 配了作用域却没填范围：宁可不生效，也不要当成全书资料漏出去
            continue
        elif d.scope == "volume":
            if chapter is not None and str(chapter.volume) == ref:
                out.add(d.id)
        elif d.scope == "chapter":
            if chapter is not None and chapter.id == ref:
                out.add(d.id)
        elif d.scope == "character" and (ref in names or ref in ids):
            out.add(d.id)
    return out


def build_query(project: Project, chapter, instruction: str) -> str:
    parts = [instruction.strip()]
    if chapter is not None:
        parts.append(chapter.title)
        parts.extend(sc.intent for sc in chapter.scenes)
        parts.extend(sc.location for sc in chapter.scenes)
        names = {c.name for c in project.characters if c.id in present_ids(project, chapter)}
        parts.extend(sorted(names))
    return " ".join(p for p in parts if p)[:1200]


def _plain(text: str) -> str:
    """去掉 Markdown 井号，保留分行。资料是拿来读的，不是拿来渲染的。"""
    import re

    return re.sub(r"(?m)^#{1,6}\s*", "", text).strip()


def _pinned_text(pid: str, docs: list[KDoc], budget: int) -> tuple[str, list[dict]]:
    blocks: list[str] = []
    meta: list[dict] = []
    used = 0
    for d in docs:
        body = _plain(store.read_text(pid, d.id))
        if not body:
            continue
        cost = _est(body)
        if used + cost > budget:
            keep_chars = max((budget - used) * 2, 0)
            if keep_chars < 120:
                break
            body = body[:keep_chars] + "…"
            cost = budget - used
        title = d.title + ("（AI 整理）" if d.source == "agent" else "")
        blocks.append(f"《{title}》\n{body}")
        meta.append({"doc_id": d.id, "title": d.title, "heading": "",
                     "chars": len(body), "score": 0.0, "always": True})
        used += cost
        if used >= budget:
            break
    return "\n\n".join(blocks), meta


def build_block(
    project: Project,
    *,
    task: str = "auto",
    instruction: str = "",
    chapter_id: str = "",
    budget_tokens: int = DEFAULT_BUDGET,
) -> tuple[str, list[dict]]:
    """返回 (给模型看的文本, 给界面看的命中清单)。空知识库返回 ("", [])。"""
    docs = store.list_docs(project.id)
    if not docs:
        return "", []
    chapter = project.chapter(chapter_id) if chapter_id else None
    allowed = allowed_ids(project, chapter)
    if not allowed:
        return "", []

    # 前言也是要花 token 的，先从预算里扣掉，否则「560 的预算」实际会喂 620
    content_budget = max(budget_tokens - _est(PREAMBLE), 120)

    enabled = [d for d in docs if d.enabled and d.id in allowed]
    pinned = [d for d in enabled if d.always]
    pinned_text, meta = _pinned_text(project.id, pinned, int(content_budget * ALWAYS_SHARE))

    used = _est(pinned_text) if pinned_text else 0
    hit_text = ""
    if content_budget - used > 80:
        hits = index.search(
            project.id,
            build_query(project, chapter, instruction),
            allowed=allowed,
            top_k=8,
            per_doc=2,
        )
        pinned_ids = {d.id for d in pinned}
        lines: list[str] = []
        for h in hits:
            if h.doc_id in pinned_ids:
                continue
            label = h.label
            body = h.text.strip()
            cost = _est(body) + 6
            if used + cost > content_budget:
                keep_chars = max((content_budget - used) * 2, 0)
                if keep_chars < 120:
                    break
                body = body[:keep_chars] + "…"
                cost = content_budget - used
            lines.append(f"{label}\n{body}")
            meta.append({"doc_id": h.doc_id, "title": h.title, "heading": h.heading,
                         "chars": len(body), "score": round(h.score, 2), "always": False})
            used += cost
            if used >= content_budget:
                break
        hit_text = "\n\n".join(lines)

    if not pinned_text and not hit_text:
        return "", []

    parts = [PREAMBLE]
    if pinned_text:
        parts.append("【常驻设定】\n" + pinned_text)
    if hit_text:
        parts.append("【相关资料】\n" + hit_text)
    return "\n\n".join(parts), meta
