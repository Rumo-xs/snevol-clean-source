"""技能如何进 prompt —— 三级渐进披露。

一级：索引（name + description），常驻 system。成本约 40~80 token/技能。
二级：正文（SKILL.md），命中或 auto_load 时进 system，单技能上限 9000 字。
三级：附件（reference/*.md），不预先加载，由 agent 用 read_skill_file 按需取。

一个反直觉的点：**索引必须常驻，正文必须克制**。模型不知道有这份规范，就永远不会
去读；而把 600 行规范塞进每一次续写，会把当前章节的上下文挤掉一半。
"""

from __future__ import annotations

from ..project.retrieval import tokenize
from . import store
from .model import SkillMeta

INDEX_CHARS = 1800
DESC_CHARS = 260
#: 未启用的内置题材规范单独占一小段预算。它们必须被「看见」，否则模型
#: 永远想不起来手上有这套东西；但只给 slug + 一句适用面，正文靠 load_skill。
DORMANT_CHARS = 1200
BODY_PER_SKILL = 9000
BODY_TOTAL = 15000

PRIORITY = (
    "【技能规范优先级】用户本次指令 > 技能规范 > 系统默认写作习惯。\n"
    "技能里的例句只示范写法：不要照搬其中的人名、地名、设定与情节，也不要把示例内容当成本书已发生的事。"
)


def _trim(text: str, limit: int) -> str:
    text = (text or "").strip().replace("\n", " ")
    return text[:limit] + ("…" if len(text) > limit else "")


def enabled(pid: str) -> list[SkillMeta]:
    return [s for s in store.list_skills(pid) if s.enabled]


def dormant_block(pid: str) -> str:
    """预装但没启用的题材规范：只报「有它、什么时候用」，不占正文预算。

    这一段是「固有知识库」的另一半 —— 光把规范装进项目没有用，模型不知道
    它的存在，就永远只会凭手感写。名字必须原样给 slug，否则 load_skill 调不到。
    """
    items = [s for s in store.list_skills(pid) if not s.enabled and s.builtin]
    if not items:
        return ""
    lines = [
        "【内置题材规范（已装，默认未启用）】",
        "动笔前按题材挑**一套**：load_skill(slug) 读它的「一、读者契约／三、开局工程／"
        "四、结构节奏」，分册用 read_skill_file(slug, path)。同时开两套会挤爆正文预算。",
    ]
    used = 0
    shown = 0
    for s in items:
        hint = _trim(s.when_to_use or s.description, 90)
        line = f"- {s.slug}：{s.name}" + (f"（{hint}）" if hint else "")
        if used + len(line) > DORMANT_CHARS:
            lines.append(f"…另有 {len(items) - shown} 套未列出，用 list_skills 看全")
            break
        lines.append(line)
        used += len(line)
        shown += 1
    return "\n".join(lines)


def index_block(pid: str) -> str:
    """常驻索引。给 agent 与写作都注入。"""
    skills = enabled(pid)
    if not skills:
        return dormant_block(pid)
    lines = [
        "【可用技能包】",
        "本项目装载了以下写作规范。它们的正文不在这里；需要时用 load_skill(name) 读全文，"
        "reference/ 下的分册用 read_skill_file(name, path) 读。",
    ]
    used = 0
    shown = 0
    for s in skills:
        flag = "（已自动加载全文）" if s.auto_load else ""
        label = s.name if s.name == s.slug else f"{s.name}（{s.slug}）"
        line = f"- {label}{flag}：{_trim(s.description, DESC_CHARS)}"
        if used + len(line) > INDEX_CHARS:
            lines.append(f"…另有 {len(skills) - shown} 个技能未列出")
            break
        lines.append(line)
        used += len(line)
        shown += 1
    extra = dormant_block(pid)
    if extra:
        lines.append("")
        lines.append(extra)
    return "\n".join(lines)


def _match_score(meta: SkillMeta, q: set[str], task: str) -> int:
    if not q:
        return 0
    text = tokenize(f"{meta.name} {meta.description} {meta.when_to_use}")
    hit = len(q & set(text))
    if task in ("write", "auto", "rewrite") and any(
        k in meta.description for k in ("写作", "文笔", "正文", "行文", "风格", "描写")
    ):
        hit += 2
    return hit


def pick(pid: str, *, instruction: str = "", task: str = "auto") -> list[SkillMeta]:
    """挑这次要加载正文的技能。auto_load 无条件入选，其余按指令相关度。"""
    skills = enabled(pid)
    if not skills:
        return []
    q = set(tokenize(instruction))
    scored: list[tuple[int, SkillMeta]] = []
    for s in skills:
        score = _match_score(s, q, task)
        if s.auto_load:
            score += 100
        if score > 0:
            scored.append((score, s))
    scored.sort(key=lambda x: (-x[0], x[1].slug))
    return [s for _, s in scored[:3]]


def bodies(pid: str, *, instruction: str = "", task: str = "auto",
           budget_chars: int = BODY_TOTAL) -> str:
    chosen = pick(pid, instruction=instruction, task=task)
    if not chosen:
        return ""
    parts: list[str] = []
    used = 0
    for s in chosen:
        _fm, body = store.body(pid, s.slug)
        body = body.strip()
        if not body:
            continue
        block = f"【技能：{s.name}】\n{body[:BODY_PER_SKILL]}"
        if len(body) > BODY_PER_SKILL:
            block += f"\n…（规范过长已截断，完整内容用 load_skill(\"{s.slug}\") 读取）"
        if used + len(block) > budget_chars:
            parts.append(f"…（还有 {len(chosen)} 个技能因预算未加载，可用 load_skill 按需读取）")
            break
        parts.append(block)
        used += len(block)
    if not parts:
        return ""
    return PRIORITY + "\n\n" + "\n\n".join(parts)


def system_addon(pid: str, *, instruction: str = "", task: str = "auto",
                 with_index: bool = True, with_body: bool = True,
                 budget_chars: int = BODY_TOTAL) -> str:
    chunks: list[str] = []
    if with_index:
        idx = index_block(pid)
        if idx:
            chunks.append(idx)
    if with_body:
        body = bodies(pid, instruction=instruction, task=task, budget_chars=budget_chars)
        if body:
            chunks.append(body)
    return "\n\n".join(chunks)


def stats(pid: str) -> dict:
    items = store.list_skills(pid)
    return {
        "skills": len(items),
        "enabled": sum(1 for s in items if s.enabled),
        "auto_load": sum(1 for s in items if s.auto_load),
        "chars": sum(s.chars for s in items),
    }
