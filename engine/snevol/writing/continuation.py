"""续写：先规划 3-5 章，再逐章生成。

规划必须先给人看：一章写歪了还能删，三十章歪了就废了。
"""

from __future__ import annotations

import json
import time
import uuid
from pathlib import Path
from typing import Any

from ..agent import runner
from ..llm.protocols import openai_compat
from ..project import store, style
from . import canon
from . import spans as spans_mod

PLAN_DIR = "plans"


def _plan_dir(pid: str) -> Path:
    d = store.PROJECTS_DIR / pid / PLAN_DIR
    d.mkdir(parents=True, exist_ok=True)
    return d


def _book_context(project, last_text: str) -> str:
    bits: list[str] = []
    if project.logline:
        bits.append(f"【全书进展】{project.logline}")
    if project.premise:
        bits.append(f"【前提】{project.premise}")
    debts = [f"{d.name}（{d.planted} 埋）" for d in project.open_debts()][:8]
    if debts:
        bits.append("【未回收伏笔】" + "、".join(debts))
    names = [c.name for c in project.characters if c.role in ("主角", "配角", "反派")][:8]
    if names:
        bits.append("【主要人物】" + "、".join(names))
    try:
        prof = style.load(project.style_profile) if project.style_profile else None
        if prof is None:
            prof = style.analyze([last_text], name=project.title)
        block = prof.prompt_block()
        if block:
            bits.append(block)
    except Exception:  # noqa: BLE001
        pass
    hard = canon.constraints(project.id)
    if hard:
        bits.append(hard)
    bits.append("【上一章结尾】\n" + spans_mod.tail_outside_quotes(last_text, 700))
    return "\n".join(bits)


async def plan(pid: str, count: int = 4, model_ref: str = "") -> dict[str, Any]:
    project = store.get(pid)
    if project is None:
        raise ValueError("项目不存在")
    ordered = project.ordered()
    if not ordered:
        raise ValueError("还没有章节")
    last = ordered[-1]
    last_text = store.read_chapter(pid, last.id)

    prompt = (
        _book_context(project, last_text)
        + f"\n\n接着往下写 {count} 章。只输出 JSON：\n"
        '{"arc":"这条线的名字","chapters":[{"no":%d,"title":"章名",'
        '"goal":"本章要完成的一件事","conflict":"阻碍","turn":"转折",'
        '"cast":["出场人物"],"debts_resolve":["要回收的伏笔名"]}]}\n'
        "要求：每章一个明确目标；至少回收一条既有伏笔；不要引入超过两个新角色。\n"
        % (last.order + 1)
    )

    spec, model, key = runner._resolve_model(model_ref)
    resp = await openai_compat.call(
        spec, model,
        [{"role": "system",
          "content": "你是长篇小说的策划。规划要具体到能直接开写，不要写空话。"},
         {"role": "user", "content": prompt}],
        key, temperature=0.6, max_tokens=2000,
    )
    data = _parse_json((resp.get("content") or "").strip())
    chapters = data.get("chapters") or []
    if not chapters:
        raise ValueError("模型没有给出可用的规划")

    pid_plan = f"a{int(time.time())}-{uuid.uuid4().hex[:4]}"
    payload = {"id": pid_plan, "arc": data.get("arc", ""), "created": time.time(),
               "from_chapter": last.order, "chapters": chapters,
               "usage": resp.get("usage") or {}}
    (_plan_dir(pid) / f"{pid_plan}.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    return {"ok": True, "plan": payload}


async def write(pid: str, item: dict, model_ref: str = "",
                target_chars: int = 2600) -> dict[str, Any]:
    project = store.get(pid)
    if project is None:
        raise ValueError("项目不存在")
    ordered = project.ordered()
    last_text = store.read_chapter(pid, ordered[-1].id) if ordered else ""

    title = str(item.get("title") or "新章")[:40]
    goal = str(item.get("goal") or "")
    conflict = str(item.get("conflict") or "")
    turn = str(item.get("turn") or "")
    cast = "、".join(item.get("cast") or []) or "原有角色"
    resolve = "、".join(item.get("debts_resolve") or [])

    contract = (
        f"【本章必须完成】{goal}\n"
        f"【冲突】{conflict}\n"
        f"【转折】{turn}\n"
        + (f"【必须回收的伏笔】{resolve}\n" if resolve else "")
        + f"【出场人物】{cast}\n"
        "【禁止】新增未列出的人物；改变已确立事实；让角色知道他不可能知道的事；结尾写总结。\n"
        f"【收尾】最后一段留一个具体悬念。目标长度 {target_chars} 字左右。"
    )

    prompt = _book_context(project, last_text) + "\n\n" + contract + "\n\n直接写正文。"
    spec, model, key = runner._resolve_model(model_ref)
    resp = await openai_compat.call(
        spec, model,
        [{"role": "system",
          "content": "你是这本小说的作者，接着写下一章。只输出正文，不要标题、不要解释。"},
         {"role": "user", "content": prompt}],
        key, temperature=0.75, max_tokens=6000,
    )
    body = (resp.get("content") or "").strip()
    if len(body) < 200:
        raise ValueError("生成内容过短，已放弃写入")

    try:
        chapter = store.add_chapter(pid, title)
    except ValueError:
        chapter = store.add_chapter(pid, f"{title}（续）")
    store.write_chapter(pid, chapter.id, body)
    return {"ok": True, "chapter_id": chapter.id, "title": title,
            "chars": len(body), "usage": resp.get("usage") or {}}


def _parse_json(raw: str) -> dict:
    if raw.startswith("```"):
        raw = raw.split("\n", 1)[1] if "\n" in raw else raw
        raw = raw.rsplit("```", 1)[0]
    start, end = raw.find("{"), raw.rfind("}")
    if start >= 0 and end > start:
        raw = raw[start:end + 1]
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {}


def load_plan(pid: str, plan_id: str) -> dict | None:
    p = _plan_dir(pid) / f"{plan_id}.json"
    if not p.exists():
        return None
    return json.loads(p.read_text(encoding="utf-8"))
