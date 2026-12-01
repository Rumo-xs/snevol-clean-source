"""记忆回落：每章写完后把该记住的东西写回去。

之前每章只是落盘 + 存个摘要，角色卡永远停留在开写前那一版。
这里补上四条回落：

    1. 章节梗概 → chapter.summary（150 字）+ chapter.beats（事件要点）
    2. 登场名单 → chapter.cast，角色卡里没有的自动建档（哪怕是混混）
    3. 角色状态 → character.status / location（当前状态，不是首次设定）
    4. 客观事实 → project.facts（已有）

四件事一次并行抽完，再统一写回，避免互相覆盖。
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import time

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from . import facts as facts_mod
from . import state as state_mod
from . import store
from .store import Character, Project

MAX_CHARS = 7000

# 回落是后台活，不能无限期挂着。上游卡住时（网关半死、流不结束）原来的行为是
# 一直等 httpx 的 600s 读超时：压测里表现为整条流水线停在 chapter_done 之后
# 一动不动，界面上是「写完了但一直没有回落结果」。给一个总预算，超时就明说
# 超时，并且**不把这一章记成「已抽过」**，下次还能重试。
ABSORB_TIMEOUT = float(os.environ.get("SNEVOL_ABSORB_TIMEOUT", "180"))

DIGEST_PROMPT = """读这一章，输出三样东西。

{
  "summary": "本章梗概，不超过 150 字。写清谁做了什么、局面怎么变成现在这样。不要评价、不要续写。",
  "beats": ["事件1", "事件2", "事件3"],
  "cast": [{"name": "角色名", "brief": "这个人在这场里干了什么，一句话"}]
}

beats：3-5 条，按发生顺序，每条一句话，写"发生了什么"不是"他感到什么"。
cast：**所有开口说话或做出动作的人**，包括只出现一次的路人、护士、司机、混混。
      不要因为"不重要"就漏掉 —— 漏登的人下次再出场就会被当成新角色重新建档。

只输出 JSON，不要解释。"""


async def _digest(project: Project, chapter_id: str, text: str,
                  model_ref: str = "") -> dict:
    chapter = project.chapter(chapter_id)
    title = chapter.display if chapter else chapter_id
    prompt = f"【第 {chapter_id} 章《{title}》】\n\n{text[:MAX_CHARS]}\n\n{DIGEST_PROMPT}"
    try:
        out, _u, _p, _m = await llm_router.complete(
            CompletionRequest(
                model=model_ref or None,
                messages=[Message.user(prompt)],
                task="chapter.digest",
                project_id=getattr(project, "id", ""),
                max_tokens=24000,
                reasoning_effort="minimal",
                temperature=0.2,
                caps=["chat"],
            )
        )
    except Exception:  # noqa: BLE001
        return {}

    raw = out.strip()
    if raw.startswith("```"):
        raw = re.sub(r"^```[a-zA-Z]*\n?", "", raw)
        raw = re.sub(r"\n?```$", "", raw)
    start, end = raw.find("{"), raw.rfind("}")
    if start < 0 or end < 0:
        return {}
    try:
        data = json.loads(raw[start:end + 1])
    except json.JSONDecodeError:
        return {}
    return data if isinstance(data, dict) else {}


def normalize_name(name: str) -> str:
    """名字规范化。同一人在不同章节会被叫成「301的女人」「301女人」
    「301那女人（写信人）」，不规范化就会各建一张卡。"""
    n = re.sub(r"[（(【\[].*?[)）】\]]", "", name or "")
    for ch in ("的", "那", "这", "·", "・", " ", "　"):
        n = n.replace(ch, "")
    return n.strip()


def _find(project: Project, name: str) -> Character | None:
    name = name.strip()
    if not name:
        return None
    norm = normalize_name(name)
    for c in project.characters:
        if c.name == name or name in c.aliases:
            return c
        if normalize_name(c.name) == norm:
            return c
        if any(normalize_name(a) == norm for a in c.aliases):
            return c
    return None


# 过于泛化的称呼，指向不明，不单独建档（否则"护士""医生"会灌满角色表）
GENERIC = {
    "护士", "医生", "大夫", "司机", "警察", "服务员", "病人", "患者", "路人",
    "保安", "店员", "前台", "护工", "保安员", "出租车司机", "外卖员", "邻居",
}


def _alias_of(project: Project, name: str) -> Character | None:
    """新名是某个已建档角色名的简称/含称，就并进对方的别名。

    「护士」⊂「急诊护士」→ 同一人；「病房护士」与「急诊护士」互不包含 → 两个人。
    """
    n = normalize_name(name)
    if len(n) < 2:
        return None
    for c in project.characters:
        cn = normalize_name(c.name)
        if n != cn and n in cn and len(cn) - len(n) >= 2:
            if n not in c.aliases:
                c.aliases.append(n)
            return c
    return None


def _register(project: Project, chapter_id: str, name: str, brief: str,
              condition: str = "", location: str = "") -> Character:
    """新角色自动建档。先给最小可用档案，等人有空再补详细。"""
    ids = {c.id for c in project.characters}
    n = len(project.characters) + 1
    cid = f"c{n}"
    while cid in ids:
        n += 1
        cid = f"c{n}"
    ch = Character(
        id=cid,
        name=name.strip(),
        role="龙套",
        desc=(brief or "").strip()[:120],
        first_chapter=chapter_id,
        status=condition[:40],
        location=location[:40],
        updated=time.time(),
    )
    project.characters.append(ch)
    return ch


def _backfill_character(project: Project, chapter_id: str, st) -> bool:
    """把本章状态回落到角色卡。返回是否新建了档案。"""
    if st.character.strip() in GENERIC:
        return False
    c = _find(project, st.character) or _alias_of(project, st.character)
    if c is None:
        c = _register(project, chapter_id, st.character, st.desc,
                      st.condition, st.location)
        return True
    if st.condition:
        c.status = st.condition[:40]
    if st.location:
        c.location = st.location[:40]
    if st.desc and not c.desc:
        c.desc = st.desc[:120]
    if not c.first_chapter:
        c.first_chapter = chapter_id
    c.updated = time.time()
    return False


async def absorb(project_id: str, chapter_id: str, model_ref: str = "") -> dict:
    """一章写完后跑一次。四路抽取并行，结果统一回写。"""
    project = store.get(project_id)
    if project is None:
        return {"ok": False, "reason": "项目不存在"}
    text = store.read_chapter(project_id, chapter_id)
    if len(text) < 200:
        return {"ok": False, "reason": "正文太短"}

    timed_out = False
    try:
        facts_res, states_res, digest = await asyncio.wait_for(
            asyncio.gather(
                facts_mod.extract(project, chapter_id, text, model_ref),
                state_mod.extract(project, chapter_id, text, model_ref),
                _digest(project, chapter_id, text, model_ref),
                return_exceptions=True,
            ),
            timeout=ABSORB_TIMEOUT,
        )
    except asyncio.TimeoutError:
        # 超时 = 三路都没拿到结果，且都不能算「抽过了」
        timed_out = True
        facts_res = states_res = digest = []
    new_facts = facts_res if isinstance(facts_res, list) else []
    new_states = states_res if isinstance(states_res, list) else []
    dg = digest if isinstance(digest, dict) else {}

    # 写入阶段整体串行：后台回落和用户保存同时发生时，
    # 各自持有的是不同快照，直接 save 会互相覆盖。
    # 事实这一路出错时不要把该章记为「已抽过」，否则下次不会重试。
    facts_ok = (not facts_mod.LAST_ERROR) and not timed_out
    try:
        with store.transaction(project_id) as project:
            result = _apply(project, chapter_id, new_facts, new_states, dg,
                            facts_ok=facts_ok, absorbed=not timed_out)
    except KeyError:
        return {"ok": False, "reason": "项目或章节不存在"}

    if timed_out:
        result["ok"] = True
        result["timeout"] = f"回落超过 {int(ABSORB_TIMEOUT)} 秒，本轮放弃（下次保存会重试）"
        result["fact_error"] = result["timeout"]

    # 抽取失败必须能看见：否则界面只会显示「事实 0 条」，看不出是没抽到还是没抽成
    for key, res in (("fact_error", facts_res), ("state_error", states_res),
                     ("digest_error", digest)):
        if isinstance(res, BaseException):
            result[key] = f"{type(res).__name__}: {res}"[:200]
    if not new_facts and facts_mod.LAST_ERROR:
        result["fact_error"] = facts_mod.LAST_ERROR
    return result


def _apply(project: Project, chapter_id: str, new_facts, new_states, dg,
           facts_ok: bool = True, absorbed: bool = True) -> dict:
    chapter = project.chapter(chapter_id)
    if chapter is None:
        return {"ok": False, "reason": "章节不存在"}

    # 记下抽取时的正文指纹，正文一改就能比出这些记忆过期了
    ch_hash = chapter.content_hash or store.content_hash(
        store.read_chapter(project.id, chapter_id) or "")
    if not chapter.content_hash:
        chapter.content_hash = ch_hash
    for f in new_facts:
        f.source_hash = ch_hash
    for st in new_states:
        st.source_hash = ch_hash

    # 1. 事实
    if new_facts:
        project.facts = [f for f in project.facts if f.chapter != chapter_id]
        facts_mod.merge(project, new_facts)
    # 抽过就记一笔，哪怕 0 条：下次别再为这一章白花钱
    if facts_ok and chapter_id not in project.facts_tried:
        project.facts_tried.append(chapter_id)

    # 2. 状态 → 角色卡
    registered = 0
    if new_states:
        state_mod.merge(project, chapter_id, new_states)
        for st in new_states:
            if _backfill_character(project, chapter_id, st):
                registered += 1

    # 3. 登场名单：cast 里没建档的也补上
    cast = dg.get("cast") or []
    cast_ids: list[str] = []
    for item in cast:
        if not isinstance(item, dict):
            continue
        nm = str(item.get("name") or "").strip()
        if not nm or nm in GENERIC:
            continue
        brief = str(item.get("brief") or "").strip()
        c = _find(project, nm) or _alias_of(project, nm)
        if c is None:
            c = _register(project, chapter_id, nm, brief)
            registered += 1
        elif brief and not c.desc:
            c.desc = brief[:120]
        if c.id not in cast_ids:
            cast_ids.append(c.id)

    # 4. 章节梗概与事件要点
    summary = str(dg.get("summary") or "").strip()
    if summary:
        chapter.summary = summary[:400]
    beats = [str(b).strip()[:80] for b in (dg.get("beats") or []) if str(b).strip()]
    if beats:
        chapter.beats = beats[:6]
    if cast_ids:
        chapter.cast = cast_ids
    chapter.updated = time.time()
    # 记下「这一版正文已经回落过了」。超时/失败时不写，下次保存还会重试。
    if absorbed:
        chapter.absorbed_hash = ch_hash

    return {
        "ok": True,
        "facts": len(new_facts),
        "states": len(new_states),
        "registered": registered,
        "cast": len(cast_ids),
        "beats": len(chapter.beats),
        "summary": len(chapter.summary),
    }
