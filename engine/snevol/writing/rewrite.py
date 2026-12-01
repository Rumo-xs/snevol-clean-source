"""段落级改写：生成改写稿 → 人工确认 → 合并进正文。"""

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

LEVELS = {
    "polish": {
        "label": "润色",
        "temp": 0.3,
        "system": (
            "你是文字编辑，只做润色。\n"
            "允许：改病句、去重复词、调标点、理顺语序。\n"
            "禁止：增删情节、改对话内容、改人物动作、加形容词堆砌。\n"
            "原句能读就少动，改完必须与原意完全一致。"
        ),
    },
    "rewrite": {
        "label": "重写",
        "temp": 0.55,
        "system": (
            "你是小说作者，重写指定的段落。\n"
            "允许：重写描写与动作、调整句序、换更准确的动词。\n"
            "禁止：改变事件结果、改变人物动机、新增角色、新增设定。\n"
            "保持原段的信息量与节奏，长度控制在原文 ±30%。"
        ),
    },
    "restructure": {
        "label": "重构",
        "temp": 0.7,
        "system": (
            "你是小说作者，重构指定段落。\n"
            "允许：拆分/合并场景、调整叙述顺序、增删次要动作描写。\n"
            "禁止：改变主线事实、改变人物关系、让角色知道他不该知道的事。\n"
            "长度控制在原文 ±50%。"
        ),
    },
}


def _revision_dir(pid: str, cid: str) -> Path:
    d = store.PROJECTS_DIR / pid / "rewrites" / cid
    d.mkdir(parents=True, exist_ok=True)
    return d


def _context_block(project, cid: str, text: str) -> str:
    """改写要用的最小上下文：文风 + 在场人物 + 未回收伏笔。"""
    bits: list[str] = []
    prof = None
    try:
        if project.style_profile:
            prof = style.load(project.style_profile)
        if prof is None:
            prof = style.analyze([text], name=project.title)
        block = prof.prompt_block()
        if block:
            bits.append(block)
    except Exception:  # noqa: BLE001
        pass

    names = [c.name for c in project.characters if c.name and c.name in text]
    if names:
        lines = []
        for c in project.characters:
            if c.name in names:
                desc = c.identity or c.personality or c.speech or ""
                lines.append(f"{c.name}：{desc}".strip("："))
        if lines:
            bits.append("【在场人物】" + "；".join(lines[:6]))

    debts = [d.name for d in project.open_debts()][:6]
    if debts:
        bits.append("【未回收伏笔】" + "、".join(debts))
    hard = canon.constraints(project.id)
    if hard:
        bits.append(hard)
    return "\n".join(bits)


async def generate(
    pid: str,
    cid: str,
    span_ids: list[str],
    level: str = "rewrite",
    model_ref: str = "",
) -> dict[str, Any]:
    project = store.get(pid)
    if project is None:
        raise ValueError("项目不存在")
    chapter = project.chapter(cid)
    if chapter is None:
        raise ValueError("章节不存在")

    text = store.read_chapter(pid, cid)
    all_spans = spans_mod.split_spans(text)
    picked = [s for s in all_spans if s["id"] in set(span_ids)]
    if not picked:
        raise ValueError("没有匹配的段落")

    conf = LEVELS.get(level) or LEVELS["rewrite"]
    ctx = _context_block(project, cid, text)

    numbered = "\n".join(f"[{i+1}] {s['text']}" for i, s in enumerate(picked))
    prompt = (
        (ctx + "\n\n" if ctx else "")
        + f"下面是《{project.title}》第{chapter.order}章里的 {len(picked)} 段。"
          f"按编号逐段改写，只输出 JSON：\n"
          '{"spans":[{"no":1,"text":"改写后的这一段"}, …]}\n'
          "要求：不合并、不拆分、不增加编号；每段都要有；不要解释。\n\n"
        + numbered
    )

    spec, model, key = runner._resolve_model(model_ref)
    resp = await openai_compat.call(
        spec, model,
        [{"role": "system", "content": conf["system"]},
         {"role": "user", "content": prompt}],
        key, temperature=conf["temp"], max_tokens=6000,
    )
    raw = (resp.get("content") or "").strip()
    data = _parse_json(raw)
    items, dropped = [], []
    for i, s in enumerate(picked):
        got = next((x for x in data.get("spans", []) if int(x.get("no", 0)) == i + 1), None)
        after = (got or {}).get("text", "").strip()
        if not after:
            continue
        # 段首缩进模型经常吃掉（原文两个全角空格，它还回来一个都没有）。
        # 中文正文靠这个缩进分段，丢了以后整章排版就塌了，所以在引擎这边补回去。
        after = _restore_lead(s["text"], after)
        # 明显没写完的（结尾没有句末标点，且不足原文六成长度）不要混进改写稿：
        # 用户在图上一勾一应用，正文就少半句，比没有改写更糟。
        if _looks_cut(after, s["text"]):
            dropped.append({"id": s["id"], "before": s["text"], "after": after})
            continue
        items.append({"id": s["id"], "before": s["text"], "after": after})

    rid = f"r{int(time.time())}-{uuid.uuid4().hex[:4]}"
    payload = {
        "id": rid, "chapter": cid, "level": level,
        "model": f"{model.id}", "created": time.time(),
        "base_hash": _hash_text(text),
        "items": items,
        # 被判定为「没写完」而剔除的段落单独放，前端可以提示「这段重试」
        "dropped": dropped,
        "usage": resp.get("usage") or {},
    }
    (_revision_dir(pid, cid) / f"{rid}.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    return {"ok": True, "revision": payload}


def _hash_text(text: str) -> str:
    import hashlib
    return hashlib.sha1(text.encode("utf-8", "replace")).hexdigest()[:16]


# 句末标点。结尾不是这些字符、又明显比原文短，基本就是模型断在半路了。
_ENDS = "。！？…”』」）)!?~…—"


def _restore_lead(before: str, after: str) -> str:
    """把原文的段首缩进还给改写结果。中文正文靠这两个全角空格分段。"""
    lead = before[: len(before) - len(before.lstrip())]
    if not lead or after.startswith(lead):
        return after
    return lead + after.lstrip()


def _looks_cut(after: str, before: str) -> bool:
    a, b = after.strip(), before.strip()
    if not a:
        return False
    if a[-1] in _ENDS:
        return False
    # 原文收了句、改写收不住，且短了一截 —— 就是断在半路
    return len(a) < len(b) * 0.9


def _parse_json(raw: str) -> dict:
    raw = raw.strip()
    if raw.startswith("```"):
        raw = raw.split("\n", 1)[1] if "\n" in raw else raw
        raw = raw.rsplit("```", 1)[0]
    start = raw.find("{")
    end = raw.rfind("}")
    if start >= 0 and end > start:
        raw = raw[start:end + 1]
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {}


def load(pid: str, cid: str, rid: str) -> dict | None:
    p = _revision_dir(pid, cid) / f"{rid}.json"
    if not p.exists():
        return None
    return json.loads(p.read_text(encoding="utf-8"))


def apply(pid: str, cid: str, rid: str, span_ids: list[str] | None = None) -> dict[str, Any]:
    rev = load(pid, cid, rid)
    if rev is None:
        raise ValueError("改写稿不存在")

    text = store.read_chapter(pid, cid)
    current = spans_mod.split_spans(text)
    by_id = {s["id"]: s for s in current}
    now_hash = _hash_text(text)

    accepted, conflicts = [], []
    for item in rev["items"]:
        if span_ids and item["id"] not in span_ids:
            continue
        target = by_id.get(item["id"])
        # 段落 ID 的后半是内容指纹：对不上说明正文已经变了
        if target is None or target["text"].strip() != item["before"].strip():
            conflicts.append(item["id"])
            continue
        target["text"] = item["after"]
        accepted.append(item["id"])

    if accepted:
        store.write_chapter(pid, cid, spans_mod.rejoin(current))
    return {"ok": True, "applied": accepted, "conflicts": conflicts,
            "base_changed": now_hash != rev["base_hash"]}
