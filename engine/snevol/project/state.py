"""角色状态机：静态人设不是状态。

角色卡只说"林知夏是心外科医生"，但写第 20 章需要知道的是：
她现在在哪、身体什么情况、她此刻知不知道陈屿的病情、和周砚的关系变没变。
这些每章都在变，必须按章记录成轨迹，而不是覆盖成一份最新快照。
"""

from __future__ import annotations

import json
import re

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from . import store
from .store import CharState, Project

MAX_CHARS = 6000

EXTRACT_PROMPT = """读这一章，记录**每个出场角色在本章结束时的状态**。

只记录到"本章末尾"这一刻仍然成立的状态，不要写中途的变化过程。

每个角色输出：
{
  "character": "角色名（用正文里最常用的称呼）",
  "desc": "这人是谁，一句话（只在首次出现时给，老角色可留空）",
  "location": "此刻在哪（具体到场所）",
  "condition": "身体与情绪状态（伤病、疲惫、崩溃、平静等）",
  "knows": ["此刻他/她已经知道的关键信息"],
  "relations": {"对方角色名": "当前关系状态，如 冷战 / 已坦白 / 互相回避"}
}

**所有开口说话或做出动作的人都要列出来，包括只出现一次的路人、护士、混混。**
不要因为"不重要"就跳过 —— 漏登一个人，后面他再出现就会被当成新角色。

要求：
- location / condition 各不超过 20 字
- knows 最多 3 条，只写"信息"，不写情绪
- relations 只写本章有变化的对手戏角色
- 没出场的角色不要输出

只输出 JSON 数组，不要解释。"""


def _parse(raw: str, chapter_id: str) -> list[CharState]:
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
    if not isinstance(items, list):
        return []

    out: list[CharState] = []
    for item in items[:12]:
        if not isinstance(item, dict):
            continue
        name = str(item.get("character") or "").strip()
        if not name:
            continue
        knows = item.get("knows") or []
        relations = item.get("relations") or {}
        out.append(CharState(
            character=name,
            desc=str(item.get("desc") or "").strip()[:120],
            chapter=chapter_id,
            location=str(item.get("location") or "").strip()[:40],
            condition=str(item.get("condition") or "").strip()[:40],
            knows=[str(k).strip()[:60] for k in knows if str(k).strip()][:3],
            relations={str(k): str(v)[:30] for k, v in relations.items()
                       if str(k).strip()} if isinstance(relations, dict) else {},
        ))
    return out


def newcomers(project: Project, states: list[CharState]) -> list[CharState]:
    """这一章出现的、角色卡里还没有的人。哪怕只是混混也要登记。"""
    known = {c.name for c in project.characters}
    known |= {a for c in project.characters for a in c.aliases}
    return [s for s in states if s.character not in known]


async def extract(project: Project, chapter_id: str, text: str,
                  model_ref: str = "") -> list[CharState]:
    chapter = project.chapter(chapter_id)
    title = chapter.display if chapter else chapter_id
    # 带上角色名清单，避免模型写出"林医生"这种称谓变体
    names = "、".join(c.name for c in project.characters) or "（无角色卡）"
    prompt = (
        f"【已知角色】{names}\n\n"
        f"【第 {chapter_id} 章《{title}》】\n\n{text[:MAX_CHARS]}\n\n{EXTRACT_PROMPT}"
    )
    try:
        out, _u, _p, _m = await llm_router.complete(
            CompletionRequest(
                model=model_ref or None,
                messages=[Message.user(prompt)],
                task="state.extract",
                project_id=getattr(project, "id", ""),
                # 同 facts：预算必须覆盖思维链 + 正文，否则正文 0 字、静默返回 []
                max_tokens=24000,
                reasoning_effort="minimal",
                temperature=0.1,
                caps=["chat"],
            )
        )
    except Exception:  # noqa: BLE001
        return []
    return _parse(out, chapter_id)


def merge(project: Project, chapter_id: str, states: list[CharState]) -> int:
    """按章替换。同一章重跑时整体覆盖，不叠历史垃圾。"""
    project.states = [s for s in project.states if s.chapter != chapter_id]
    project.states.extend(states)
    project.states.sort(key=lambda s: (s.chapter, s.character))
    return len(states)


def latest_before(project: Project, chapter_id: str) -> list[CharState]:
    """取每个角色在目标章之前最后一次出现的状态。

    这是"记忆"的核心：写第 20 章时，要看到第 19 章末尾每个人是什么状态，
    而不是一句笼统的人设。
    """
    best: dict[str, CharState] = {}
    for s in project.states:
        if s.chapter >= chapter_id:
            continue
        prev = best.get(s.character)
        if prev is None or s.chapter > prev.chapter:
            best[s.character] = s
    return list(best.values())


def inject_block(project: Project, chapter_id: str, budget_tokens: int = 520) -> str:
    states = latest_before(project, chapter_id)
    if not states:
        return ""
    hashes = {c.id: c.content_hash for c in project.chapters}
    lines: list[str] = []
    used = 0
    for s in states:
        stale = store.is_stale(hashes.get(s.chapter, ""), s.source_hash)
        mark = "⚠" if stale else ""
        parts = [f"- {mark}{s.character}（截至 {s.chapter}）"]
        if s.location:
            parts.append(f"在{s.location}")
        if s.condition:
            parts.append(s.condition)
        if s.knows:
            parts.append("已知：" + "；".join(s.knows))
        if s.relations:
            rel = "，".join(f"与{k}{v}" for k, v in s.relations.items())
            parts.append(rel)
        line = "，".join(parts)
        cost = len(line) + 2
        if used + cost > budget_tokens:
            lines.append("…其余角色状态从略")
            break
        lines.append(line)
        used += cost
    return "\n".join(lines)


def timeline(project: Project, character: str) -> list[CharState]:
    return [s for s in project.states if s.character == character]
