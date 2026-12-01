"""事实库：抽取 + 确定性校验。

分工很明确：
- 抽取交给 LLM（读懂正文里确立了哪些具体细节）
- **比对交给代码**（同一 key 出现两个不同值就是冲突，不靠模型判断）

这是唯一能"保证"的路径 —— 模型会漏、会自己编，代码不会。
"""

from __future__ import annotations

import json
import re
import unicodedata

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from . import store
from .store import Fact, Project

MAX_CHARS = 7000
MAX_FACTS_PER_CHAPTER = 24

EXTRACT_PROMPT = """从下面这章正文里抽取"已确立的客观事实"。

只抽会被后文引用的具体细节：
- 人物：年龄、职业、家人、身体特征（疤痕/胎记）、随身物品、住处
- 地点：名称与可辨认特征（哪条街、什么店、门的颜色）
- 时间：季节、年份、时长、先后顺序
- 事件：谁做了什么、结果是什么、当时谁在场

不要抽：情绪、心理活动、修辞、评价、比喻。

每条输出一个对象：
{"key":"实体.属性","value":"具体内容","entity":"实体名","quote":"原文短句，20字内"}

key 规则（必须严格遵守，否则比对失效）：
- 只能是两级：实体.属性
- 属性必须从下面这 10 个里选，不许自造：
  身份 / 外形 / 物品 / 住处 / 地点 / 时间 / 经过 / 结果 / 关系 / 状态
- 「外形」包含疤痕、身高、发型、胎记等一切身体特征
- 「经过」写事件怎么发生的，「结果」写最终落到了什么
- 同一实体同一属性只留一条，取最完整的那条

示例：
{"key":"陈屿.疤.来源","value":"学校东门报刊亭的玻璃","entity":"陈屿","quote":"砸的是报刊亭的玻璃"}

只输出 JSON 数组，不要任何解释。最多 20 条，优先输出最具体的。"""


ATTRS = ["身份", "外形", "物品", "住处", "地点", "时间", "经过", "结果", "关系", "状态"]

# 最近一次抽取为什么一条都没抽到。空串 = 没失败。
# 这个变量存在的唯一目的：不让「0 条事实」无声无息地流进项目里 ——
# 之前推理模型把 max_tokens 全烧在思维链上，正文 0 字，这里 `except: return []`
# 一路静默，界面上只看到「事实 0 条」，查了很久才找到根因。
LAST_ERROR = ""

# 模型偶尔会自造属性，映射到最近的枚举
_ATTR_ALIAS = {
    "外貌": "外形", "身体": "外形", "疤": "外形", "伤": "外形", "长相": "外形",
    "年龄": "身份", "职业": "身份", "家人": "关系",
    "事件": "经过", "过程": "经过", "原因": "经过",
    "伤势": "结果", "结局": "结果",
}

# 值里出现这些，说明是可比对的具体信息
_NUM = re.compile(r"[一二三四五六七八九十百零两\d]+\s*(?:针|次|年|月|天|岁|点|厘米|公分|小时|分钟|公里)")
_PLACE = re.compile(r"[\u4e00-\u9fa5]{2,8}(亭|站|桥|路|街|巷|楼|院|校|店|厂|公园|广场|医院|学校|车站|火车站|报刊亭)")


def normalize_key(key: str, entity_hint: str = "") -> str:
    """强制两级 key。模型给「陈屿.膝盖.疤」要收成「陈屿.外形」。"""
    parts = [p.strip() for p in key.split(".") if p.strip()]
    if not parts:
        return ""
    entity = parts[0]
    # 从后往前扫每个片段：「陈屿.疤.位置」要看出「疤」属于外形，
    # 只取最后一段会误判成「状态」。
    for part in reversed(parts[1:]):
        if part in ATTRS:
            return f"{entity}.{part}"
        if part in _ATTR_ALIAS:
            return f"{entity}.{_ATTR_ALIAS[part]}"
        for a in ATTRS:
            if a in part:
                return f"{entity}.{a}"
        for k, v in _ATTR_ALIAS.items():
            if k in part:
                return f"{entity}.{v}"
    return f"{entity}.状态"


def _norm(text: str) -> str:
    """归一化：去标点空格、统一全半角。用于粗粒度比对。"""
    s = unicodedata.normalize("NFKC", text or "")
    s = re.sub(r"[\s，。、；：！？,.;:!?\"'“”‘’（）()《》〈〉—…·]", "", s)
    return s.lower()


def conflict(old: str, new: str) -> bool:
    """同一 key 的两个值是否冲突。

    一方包含另一方视为补充（不报）。互不包含时再分两级：
    值里出现不同的数字/专名 → 硬冲突（缝六针 vs 缝九针、报刊亭 vs 火车站）；
    其余算软冲突，只提示不标红，避免刷一堆假警报。
    """
    a, b = _norm(old), _norm(new)
    if not a or not b or a == b:
        return False
    if a in b or b in a:
        return False
    return True


def severity(old: str, new: str) -> str:
    """hard = 具体信息打架；soft = 只是说法不同。"""
    if set(_NUM.findall(old)) != set(_NUM.findall(new)) and (
        _NUM.search(old) or _NUM.search(new)
    ):
        return "hard"
    po, pn = set(_PLACE.findall(old)), set(_PLACE.findall(new))
    if po and pn and po != pn:
        return "hard"
    return "soft"


async def extract(project: Project, chapter_id: str, text: str,
                  model_ref: str = "") -> list[Fact]:
    global LAST_ERROR
    LAST_ERROR = ""
    chapter = project.chapter(chapter_id)
    title = chapter.display if chapter else chapter_id
    prompt = f"【第 {chapter_id} 章《{title}》】\n\n{text[:MAX_CHARS]}\n\n{EXTRACT_PROMPT}"

    try:
        out, _u, _p, _m = await llm_router.complete(
            CompletionRequest(
                model=model_ref or None,
                messages=[Message.user(prompt)],
                task="facts.extract",
                project_id=getattr(project, "id", ""),
                # 预算要给够：推理链和正文共用 max_tokens。实测 7000 会被思维链
                # 全部吃掉、正文 0 字、最后抽出 0 条事实（而且一声不响）。
                max_tokens=24000,
                reasoning_effort="minimal",
                temperature=0.1,
                caps=["chat"],
            )
        )
    except Exception as exc:  # noqa: BLE001 - 抽取失败不该炸掉整章回落
        LAST_ERROR = f"{type(exc).__name__}: {exc}"[:200]
        return []

    if not out.strip():
        LAST_ERROR = "模型返回空正文"
        return []
    facts = _parse(out, chapter_id)
    if facts:
        return facts
    # 「一条都没抽到」有三种可能，别一概而论报警：
    #   ① 正文确实没有可抽的细节 → 模型回 [] 或一句说明，正常
    #   ② 模型想按契约输出但 JSON 写坏了 → 必须报（否则又变回静默 0 条）
    #   ③ 模型长篇讲道理 → 也要报
    looks_json = "{" in out or "[{" in out or '["' in out
    if looks_json:
        LAST_ERROR = "返回内容无法解析成事实数组"
    elif len(out.strip()) > 400:
        LAST_ERROR = "模型没按 JSON 数组输出"
    return []


def _parse(raw: str, chapter_id: str) -> list[Fact]:
    raw = raw.strip()
    if raw.startswith("```"):
        raw = re.sub(r"^```[a-zA-Z]*\n?", "", raw)
        raw = re.sub(r"\n?```$", "", raw)
    start = raw.find("[")
    end = raw.rfind("]")
    if start < 0 or end < 0:
        return []
    try:
        items = json.loads(raw[start:end + 1])
    except json.JSONDecodeError:
        return []
    if not isinstance(items, list):
        return []

    facts: list[Fact] = []
    seen: set[str] = set()
    for item in items[:MAX_FACTS_PER_CHAPTER]:
        if not isinstance(item, dict):
            continue
        raw_key = str(item.get("key") or "").strip()
        value = str(item.get("value") or "").strip()
        if not raw_key or not value:
            continue
        key = normalize_key(raw_key, str(item.get("entity") or ""))
        if not key:
            continue
        if key in seen:
            continue
        seen.add(key)
        facts.append(Fact(
            key=key,
            value=value,
            chapter=chapter_id,
            quote=str(item.get("quote") or "")[:60],
            entity=str(item.get("entity") or key.split(".")[0]).strip(),
        ))
    return facts


def violations_of(project: Project, new_facts: list[Fact]) -> list[dict]:
    """新抽出的事实与既有事实逐条比对，返回冲突清单。纯函数，无副作用。"""
    existing: dict[str, list[Fact]] = {}
    for f in project.facts:
        existing.setdefault(f.key, []).append(f)

    out: list[dict] = []
    for nf in new_facts:
        for old in existing.get(nf.key, []):
            if old.chapter == nf.chapter:
                continue
            if conflict(old.value, nf.value):
                out.append({
                    "severity": severity(old.value, nf.value),
                    "key": nf.key,
                    "entity": nf.entity or old.entity,
                    "old_value": old.value,
                    "old_chapter": old.chapter,
                    "old_quote": old.quote,
                    "new_value": nf.value,
                    "new_chapter": nf.chapter,
                    "new_quote": nf.quote,
                })
    return out


def merge(project: Project, new_facts: list[Fact]) -> tuple[int, int]:
    """把新事实并入项目。同 key 且不冲突的视为补充（保留更具体的那条）。

    返回 (新增条数, 更新条数)。
    """
    index = {f.key: f for f in project.facts}
    added = updated = 0
    for nf in new_facts:
        old = index.get(nf.key)
        if old is None:
            project.facts.append(nf)
            index[nf.key] = nf
            added += 1
            continue
        # 冲突时保留旧的：新的是错的还是旧的是错的，得人来判，代码不擅自改
        if not conflict(old.value, nf.value):
            if len(nf.value) > len(old.value):
                old.value, old.quote, old.chapter = nf.value, nf.quote, nf.chapter
                updated += 1
    return added, updated


def inject_block(project: Project, entities: list[str], budget_tokens: int = 600) -> str:
    """生成"已确立事实"块，注入写作上下文。

    这是"写之前"的防线：模型动笔前就看到这些细节，少编一半。
    """
    facts = project.facts_for(entities)
    if not facts:
        return ""
    # 按章倒序：写第 34 章时最需要的是最近几章确立的细节，
    # 而不是第 1 章的「陈屿 27 岁」。正序会让早期事实占满整个预算。
    facts = sorted(facts, key=lambda f: f.chapter, reverse=True)
    hashes = {c.id: c.content_hash for c in project.chapters}
    lines: list[str] = []
    used = 0
    stale_marked = 0
    for f in facts:
        # 正文改过、事实没重抽 → 打标记。不丢，但让人看见它可能过时了
        stale = store.is_stale(hashes.get(f.chapter, ""), f.source_hash)
        mark = "⚠" if stale else ""
        line = f"- {mark}{f.key}：{f.value}"
        if stale:
            stale_marked += 1
        cost = len(line) + 2
        if used + cost > budget_tokens:
            lines.append("…其余已确立事实从略")
            break
        lines.append(line)
        used += cost
    if stale_marked:
        lines.append(f"（⚠ 标记的 {stale_marked} 条来自旧版正文，可能已过时）")
    return "\n".join(lines)


def all_violations(project: Project) -> list[dict]:
    """全量自查：同一 key 的所有值两两比对。用于体检，不影响写作。"""
    by_key: dict[str, list[Fact]] = {}
    for f in project.facts:
        by_key.setdefault(f.key, []).append(f)

    out: list[dict] = []
    for key, items in by_key.items():
        for i in range(len(items)):
            for j in range(i + 1, len(items)):
                a, b = items[i], items[j]
                if a.chapter == b.chapter:
                    continue
                if conflict(a.value, b.value):
                    out.append({
                        "severity": severity(a.value, b.value),
                        "key": key,
                        "entity": a.entity or b.entity,
                        "old_value": a.value,
                        "old_chapter": a.chapter,
                        "old_quote": a.quote,
                        "new_value": b.value,
                        "new_chapter": b.chapter,
                        "new_quote": b.quote,
                    })
    out.sort(key=lambda v: (v["key"], v["old_chapter"]))
    return out
