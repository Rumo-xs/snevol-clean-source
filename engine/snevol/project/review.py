"""审阅（Critic）：每章落盘后过一遍，不通过就打回。

两道关，顺序固定：
1. 确定性检查 —— 事实冲突，纯代码，零成本零漏报
2. 语义审阅 —— 状态矛盾、计划偏离、文风漂移，交给模型，但只报确凿的

只有 hard 问题才阻断；soft 只提示。审阅意见会回喂给重写。
"""

from __future__ import annotations

import json
import re

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from . import facts as facts_mod
from . import retrieval
from . import state as state_mod
from . import store
from .store import Project

MAX_CHARS = 7000

REVIEW_PROMPT = """你是这部小说的责任编辑。审这一章。

【角色本章之前的状态】
{states}

【已确立的事实】
{facts}

【本章计划】
{plan}

【同类场景的历史写法】
{similar}

【待审正文】
{text}

检查四个方面，只报**确实有问题**的：

1. state —— 角色状态矛盾：出现在不该出现的地方、做了身体状况不允许的事、
   知道了此刻还不该知道的信息
2. fact —— 与前文确立的数字、专名、关系不一致
3. plan —— 计划里要求的没写，或写了计划之外的人/事
4. style —— 文风漂移：人称变了、句长整体突变、角色口癖消失
5. repeat —— 与「同类场景的历史写法」高度雷同：同样的冲突推进方式、
   同样的对话节奏、同样的转折点。只是同题材不算，要看**写法**是否重复。

每条输出一个对象：
{{"type":"state|fact|plan|style|repeat","severity":"hard|soft","detail":"问题是什么，一句话","quote":"原文证据，30字内"}}

判据：
- hard：读者会明确觉得"这不对"
- soft：只是可以更好

**没有问题就输出空数组 []。为了凑数硬报比漏报更糟。**
只输出 JSON 数组，不要解释。"""


def _parse(raw: str) -> list[dict]:
    raw = raw.strip()
    if raw.startswith("```"):
        raw = re.sub(r"^```[a-zA-Z]*\n?", "", raw)
        raw = re.sub(r"\n?```$", "", raw)
    start, end = raw.find("["), raw.rfind("]")
    if start < 0 or end < 0:
        return []
    try:
        items = json.loads(raw[start:end + 1])
    except json.JSONDecodeError:
        return []
    out = []
    for it in items[:10]:
        if not isinstance(it, dict):
            continue
        detail = str(it.get("detail") or "").strip()
        if not detail:
            continue
        out.append({
            "type": str(it.get("type") or "other")[:12],
            "severity": "hard" if str(it.get("severity")) == "hard" else "soft",
            "detail": detail[:160],
            "quote": str(it.get("quote") or "")[:60],
            "source": "model",
        })
    return out


def _similar_scenes(project: Project, chapter_id: str, text: str,
                    top_k: int = 3, excerpt: int = 260) -> str:
    """找同类场景的历史写法。

    只给摘要判不出"写法"是否重复 —— 摘要都长一个样。所以带原文开头一段，
    让 Critic 能真的对比句式和节奏。
    """
    current = project.chapter(chapter_id)
    query = " ".join(filter(None, [
        current.title if current else "",
        " ".join(sc.intent for sc in current.scenes) if current else "",
        text[:400],
    ]))
    if not query.strip():
        return "（无）"
    index = retrieval.MemoryIndex(project)
    hits = index.search(query, top_k=top_k + 4, kinds=("summary",))

    blocks: list[str] = []
    for d in hits:
        ch = d.ref
        if ch.id == chapter_id or any(ch.display in b for b in blocks):
            continue
        body = store.read_chapter(project.id, ch.id)
        snippet = body[:excerpt].replace("\n", " ") if body else ""
        blocks.append(f"《{ch.display}》{(ch.summary or '')[:60]}\n  原文开头：{snippet}")
        if len(blocks) >= top_k:
            break
    return "\n".join(blocks) or "（没有可参照的同类章节）"


def _fact_issues(project: Project, chapter_id: str) -> list[dict]:
    """确定性那一路：只比对该章自己抽出的事实与既有事实。"""
    own = [f for f in project.facts if f.chapter == chapter_id]
    if not own:
        return []
    vs = facts_mod.violations_of(project, own)
    return [
        {
            "type": "fact",
            "severity": v["severity"],
            "detail": f"{v['key']}：{v['old_chapter']} 是「{v['old_value']}」，"
                      f"本章写成「{v['new_value']}」",
            "quote": v.get("new_quote", ""),
            "source": "code",
        }
        for v in vs
    ]


def _stale_issues(project: Project, chapter_id: str) -> list[dict]:
    """本章的事实是旧版正文抽的 —— 审阅会误报冲突，得先说清楚。"""
    chapter = project.chapter(chapter_id)
    if chapter is None or not chapter.content_hash:
        return []
    stale = [f for f in project.facts
             if f.chapter == chapter_id
             and store.is_stale(chapter.content_hash, f.source_hash)]
    if not stale:
        return []
    return [{
        "type": "fact",
        "severity": "soft",
        "detail": (f"本章有 {len(stale)} 条事实是从旧版正文抽的（正文已改过），"
                   f"下面的冲突判定可能不准，建议重跑吸收"),
        "quote": "、".join(f.key for f in stale[:3]),
        "source": "code",
    }]


async def review(project: Project, chapter_id: str, text: str) -> dict:
    issues = _fact_issues(project, chapter_id) + _stale_issues(project, chapter_id)

    states = state_mod.inject_block(project, chapter_id) or "（无）"
    fact_block = facts_mod.inject_block(project, [], 700) or "（无）"
    chapter = project.chapter(chapter_id)
    plan = ""
    if chapter is not None:
        bits = []
        if chapter.pov:
            c = next((x for x in project.characters if x.id == chapter.pov), None)
            bits.append(f"视角：{c.name if c else chapter.pov}")
        if chapter.scenes:
            for sc in chapter.scenes:
                if sc.intent:
                    bits.append(f"场景意图：{sc.intent}")
        if chapter.debts:
            bits.append("应回收伏笔：" + "、".join(chapter.debts))
        if chapter.hooks:
            bits.append("应埋设伏笔：" + "、".join(chapter.hooks))
        plan = "\n".join(bits) or "（未填章节计划）"

    similar = _similar_scenes(project, chapter_id, text)
    prompt = REVIEW_PROMPT.format(
        states=states, facts=fact_block, plan=plan,
        similar=similar, text=text[:MAX_CHARS]
    )

    try:
        out, _u, _p, _m = await llm_router.complete(
            CompletionRequest(
                messages=[Message.user(prompt)],
                task="chapter.review",
                project_id=getattr(project, "id", ""),
                max_tokens=24000,
                reasoning_effort="minimal",
                temperature=0.2,
                caps=["chat"],
            )
        )
        issues.extend(_parse(out))
    except Exception:  # noqa: BLE001 - 审阅失败不能拦住写作
        pass

    hard = [i for i in issues if i["severity"] == "hard"]
    return {
        "chapter": chapter_id,
        "verdict": "revise" if hard else "pass",
        "hard": len(hard),
        "soft": len(issues) - len(hard),
        "issues": issues,
    }


def as_rewrite_hint(result: dict) -> str:
    """把审阅意见转成重写提示。只带 hard，避免把重写带偏。"""
    hard = [i for i in result.get("issues", []) if i["severity"] == "hard"]
    if not hard:
        return ""
    lines = ["上一稿存在这些问题，重写时逐条避开："]
    for i, item in enumerate(hard, 1):
        q = f"（原文：{item['quote']}）" if item.get("quote") else ""
        lines.append(f"{i}. [{item['type']}] {item['detail']}{q}")
    return "\n".join(lines)
