"""上下文装配器。

长篇写作最致命的不是「喂太多」，而是「喂错」：把开头的摘要反复喂给写到第
一百章的模型，它当然会漂。这里按优先级 + 预算装配，并用倒序取最近章节。

层级：
    L0 全书前提 / 全书摘要
    L1 本卷摘要
    L2 最近 N 章摘要（倒序取，不是从第一章开始累加）
    L3 在场角色卡（按本章 scenes[].present 过滤）
    L4 上一章结尾原文
    L5 本章已有正文末尾
    L6 未回收伏笔
    L7 知识库资料（用户提供的设定依据，按作用域过滤 + BM25 检索）
    L8 技能规范（常驻索引 + 命中/自动加载的 SKILL.md 正文）
"""

from __future__ import annotations

import json
import time
from dataclasses import dataclass, field
from pathlib import Path

from ..knowledge import inject as kb_inject
from ..paths import ENGINE_ROOT
from ..skills import prompt as skill_prompt
from . import facts as facts_mod
from . import retrieval
from . import state as state_mod
from . import store
from .store import Chapter, Project

PROMPTS_PATH = ENGINE_ROOT / "prompts" / "zh" / "tasks.json"


def est_tokens(text: str) -> int:
    """粗估 token。

    系数是拿真实网关实测校准过的（buddy/glm-5.3，2026-10）：
        纯中文 408 字 → 真实 324 tok（0.79/字）
        纯英文 732 字 → 真实 157 tok（0.21/字）
        中英混排      → 0.84/字
    旧版用 1.0 / 0.3，系统性高估 18%~39%，圆饼会虚高。
    """
    if not text:
        return 0
    cjk = sum(1 for ch in text if "\u4e00" <= ch <= "\u9fff" or "\u3000" <= ch <= "\u303f")
    other = len(text) - cjk
    return int(cjk * 0.82 + other * 0.24)


# 预算单位是 token。总装配控制在 ~3500 token，任何 128k 模型都绰绰有余，
# 留出的空间给输出。
BUDGET = {
    "premise": 260,
    "logline": 420,
    "volume": 260,
    "prior_volumes": 520,
    "recent_chapters": 760,
    "characters": 460,
    "prev_tail": 620,
    "current_tail": 700,
    "target_text": 2600,
    "debts": 200,
    "facts": 620,
    "states": 520,
    "related": 380,
    "knowledge": 560,
}

_cache: dict[str, object] = {"mtime": 0.0, "data": {}}


def task_prompts() -> dict[str, str]:
    """热加载：文件改动后下次调用即生效。"""
    try:
        mtime = PROMPTS_PATH.stat().st_mtime
    except OSError:
        return _cache["data"] or {}  # type: ignore[return-value]
    if mtime != _cache["mtime"]:
        try:
            data = json.loads(PROMPTS_PATH.read_text("utf-8"))
            _cache["data"] = {k: v for k, v in data.items() if isinstance(v, str)}
            _cache["mtime"] = mtime
        except (OSError, json.JSONDecodeError):
            pass
    return _cache["data"] or {}  # type: ignore[return-value]


@dataclass
class Block:
    name: str
    text: str

    @property
    def chars(self) -> int:
        return len(self.text)

    @property
    def tokens(self) -> int:
        return est_tokens(self.text)


@dataclass
class ContextPack:
    system: str
    user: str
    blocks: list[Block] = field(default_factory=list)
    task: str = "auto"

    @property
    def total_chars(self) -> int:
        return sum(b.chars for b in self.blocks)

    @property
    def total_tokens(self) -> int:
        return sum(b.tokens for b in self.blocks)

    def manifest(self) -> list[dict]:
        return [{"name": b.name, "chars": b.chars, "tokens": b.tokens} for b in self.blocks]


def _clip(text: str, tokens: int) -> str:
    text = (text or "").strip()
    if est_tokens(text) <= tokens:
        return text
    # 按比例粗切，再留 10% 余量
    keep = int(len(text) * tokens / max(est_tokens(text), 1) * 0.9)
    return text[:keep] + "…"


def _tail(text: str, tokens: int) -> str:
    text = (text or "").strip()
    if est_tokens(text) <= tokens:
        return text
    keep = int(len(text) * tokens / max(est_tokens(text), 1) * 0.9)
    return "…" + text[-keep:]


def _character_sheet(project: Project, chapter: Chapter | None, budget: int) -> str:
    """只加载本章在场的人。三十个角色全塞进来等于没给。"""
    present: set[str] = set()
    if chapter is not None:
        for sc in chapter.scenes:
            present.update(sc.present)
        if chapter.pov:
            present.add(chapter.pov)

    if present:
        chars = [c for c in project.characters if c.id in present]
        # 主角永远在场，哪怕本章没点名
        chars += [c for c in project.characters if c.role == "主角" and c.id not in present]
    else:
        # 没填在场时，按重要度兜底：龙套不进上下文，避免挤掉主角的预算
        chars = [c for c in project.characters if c.role != "龙套"][:8]
        if not chars:
            chars = project.characters[:6]

    lines: list[str] = []
    used = 0
    for c in chars:
        tags = [t for t in (c.role, f"{c.age}岁" if c.age else "",
                            c.gender, c.identity) if t]
        head = f"- {c.name}" + (f"（{'/'.join(tags)}）" if tags else "")

        # 按"写作时最需要"的顺序拼：性格 > 说话方式 > 当前状态 > 外貌
        detail = [d for d in (c.personality, c.speech, c.status) if d]
        if not detail and c.desc:
            detail = [c.desc]
        line = head + ("：" + "。".join(detail) if detail else "")

        cost = est_tokens(line) + 2
        if used + cost > budget:
            lines.append("- …其余在场角色从略")
            break
        lines.append(line)
        used += cost
    return "\n".join(lines)


def _recent_index(project: Project, current: Chapter | None, budget: int) -> str:
    """倒序取最近的章节摘要。

    这是上一版最要命的错误：从第一章往后累加，写第 100 章时喂的却是第 1-13 章。
    """
    seq = project.ordered()
    if current is not None:
        seq = [c for c in seq if c.id != current.id and c.order < current.order]
    else:
        seq = [c for c in seq]

    picked: list[str] = []
    used = 0
    for ch in reversed(seq):
        body = ch.summary.strip() or "（无摘要）"
        line = f"{ch.display}：{body}"
        cost = est_tokens(line) + 2
        if used + cost > budget:
            break
        picked.append(line)
        used += cost
    picked.reverse()

    omitted = len(seq) - len(picked)
    if omitted > 0 and picked:
        picked.insert(0, f"（此前另有 {omitted} 章，已归档为更早的卷摘要）")
    return "\n".join(picked)


def _debts_block(project: Project, current: Chapter | None, budget: int) -> str:
    open_debts = project.open_debts()
    if not open_debts:
        return ""
    current_id = current.id if current else ""
    lines: list[str] = []
    used = 0
    for d in open_debts:
        overdue = bool(d.due) and bool(current_id) and d.due <= current_id
        mark = "【超期】" if overdue else ""
        line = f"- {mark}{d.name}（埋于{d.planted or '?'}{'，计划' + d.due + '回收' if d.due else ''}）"
        cost = est_tokens(line) + 2
        if used + cost > budget:
            lines.append("…其余未回收伏笔从略")
            break
        lines.append(line)
        used += cost
    return "\n".join(lines)


def _present_names(project: Project, chapter: Chapter | None) -> list[str]:
    if chapter is None:
        return []
    ids: set[str] = set()
    for sc in chapter.scenes:
        ids.update(sc.present)
    if chapter.pov:
        ids.add(chapter.pov)
    names = [c.name for c in project.characters if c.id in ids]
    # 主角总在
    names += [c.name for c in project.characters if c.role == "主角" and c.name not in names]
    return names


def assemble(
    project: Project,
    *,
    task: str = "auto",
    instruction: str = "",
    chapter_id: str = "",
    selection: str = "",
) -> ContextPack:
    tasks = task_prompts()
    task = task if task in tasks else "auto"
    system = tasks.get(task, "")
    # 技能规范挂在 system 末尾：它约束"怎么写"，不改变"这次要做什么"。
    # 索引常驻（模型才知道有这份规范），正文按命中/自动加载决定是否展开。
    if task in ("write", "auto", "rewrite", "chat"):
        addon = skill_prompt.system_addon(
            project.id, instruction=instruction, task=task,
            with_body=task in ("write", "auto", "rewrite"),
        )
        if addon:
            system = (system + "\n\n" + addon).strip()
    blocks: list[Block] = []
    current = project.chapter(chapter_id) if chapter_id else None

    if project.premise.strip():
        blocks.append(Block("全书前提", _clip(project.premise, BUDGET["premise"])))

    # 全书摘要：长篇写久了，前提不够用，需要有东西概括"到现在为止"
    if project.logline.strip() and task in ("write", "auto", "summarize", "analyze"):
        blocks.append(Block("全书进展", _clip(project.logline, BUDGET["logline"])))

    if current is not None:
        vol = project.volume_of(current.volume)
        if vol is not None and vol.summary.strip():
            blocks.append(Block(f"本卷摘要（{vol.display}）", _clip(vol.summary, BUDGET["volume"])))

        # 已完结的卷压成前情提要。否则写到第十卷时，前九卷只剩"最近 12 章"，
        # 主线等于断了。
        prior = [v for v in project.volumes if v.index < current.volume and v.summary.strip()]
        if prior:
            text = "\n".join(f"{v.display}：{v.summary}" for v in prior)
            blocks.append(Block("前情提要（已完结卷）", _clip(text, BUDGET["prior_volumes"])))

    chars = _character_sheet(project, current, BUDGET["characters"])
    if chars:
        blocks.append(Block("在场角色", chars))

    # 角色此刻在哪、知道什么、和谁什么关系 —— 这是"记忆"而不是"人设"。
    # 静态描述解决不了"她这会儿知不知道他的病"这种问题。
    if current is not None and task in ("write", "auto", "rewrite"):
        state_block = state_mod.inject_block(project, current.id, BUDGET["states"])
        if state_block:
            blocks.append(Block("角色当前状态", state_block))

    # 「写之前」的防线：把本章相关实体已确立的事实先摆在模型眼前，
    # 让它不必靠摘要去回忆细节，少编一半。
    if task in ("write", "auto", "rewrite"):
        names = _present_names(project, current)
        fact_block = facts_mod.inject_block(project, names, BUDGET["facts"])
        if fact_block:
            blocks.append(Block("已确立事实", fact_block))

    # 用户自己放的设定资料。放在事实之后、最近章节之前：
    # 它属于"这一章的依据"，但不是"已经写到哪儿"，不该压住连续性信息。
    if task in ("write", "auto", "rewrite", "analyze"):
        kb_text, kb_hits = kb_inject.build_block(
            project,
            task=task,
            instruction=instruction,
            chapter_id=current.id if current is not None else "",
            budget_tokens=BUDGET["knowledge"],
        )
        if kb_text:
            blocks.append(Block(f"知识库资料（{len(kb_hits)} 段）", kb_text))

    if task in ("write", "auto", "analyze", "summarize"):
        index = _recent_index(project, current, BUDGET["recent_chapters"])
        if index:
            blocks.append(Block("最近章节", index))

    if current is not None:
        prev = project.previous(current.id)
        if prev is not None and task in ("write", "auto", "rewrite"):
            tail = store.tail_text(project.id, prev.id, BUDGET["prev_tail"] * 2)
            if tail.strip():
                blocks.append(Block(f"上一章结尾（{prev.display}）", _tail(tail, BUDGET["prev_tail"])))

        if task == "summarize":
            # 总结要看原文，不能拿摘要再总结一遍
            body = store.read_chapter(project.id, current.id)
            if body.strip():
                blocks.append(
                    Block(f"目标章节正文（{current.display}）", _clip(body, BUDGET["target_text"]))
                )
        elif task in ("write", "auto", "rewrite"):
            body = store.read_chapter(project.id, current.id)
            if body.strip():
                blocks.append(
                    Block(f"本章已有正文（{current.display}）", _tail(body, BUDGET["current_tail"]))
                )

        debts = _debts_block(project, current, BUDGET["debts"])
        if debts and task in ("write", "auto"):
            blocks.append(Block("未回收伏笔", debts))

    # 按主题取记忆：当前这场戏跟什么有关，而不是只看最近发生了什么。
    # 之前只有时间倒序，写到"旧疤"那场时，三年前的细节永远排不上号。
    if current is not None and task in ("write", "auto", "rewrite"):
        q = " ".join(filter(None, [
            " ".join(sc.intent for sc in current.scenes),
            " ".join(sc.location for sc in current.scenes),
            current.title,
        ]))
        related = retrieval.related_block(project, q, BUDGET["related"])
        if related:
            blocks.append(Block("相关记忆", related))

    if selection.strip():
        blocks.append(Block("选中片段", _clip(selection, BUDGET["target_text"])))

    # 用户指令永远原样保留
    user_parts = [f"【{b.name}】\n{b.text}" for b in blocks]
    if instruction.strip():
        user_parts.append(f"【本次指令】\n{instruction.strip()}")
    user = "\n\n".join(user_parts)

    return ContextPack(system=system, user=user, blocks=blocks, task=task)


def assemble_system_only(task: str) -> str:
    return task_prompts().get(task, "")


def touch_prompts() -> dict[str, object]:
    return {"path": str(PROMPTS_PATH), "mtime": time.time(), "tasks": list(task_prompts())}
