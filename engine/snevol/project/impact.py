"""修改影响分析：改了第 N 章，哪些地方会跟着崩。

长篇最怕的不是写错，是改了一处忘了别处。改完第 5 章的一句设定，
第 12 章引用它、第 20 章又复述一遍、第 30 章拿它当转折依据 ——
这些都得让人看见，而不是等读者发现。

纯数据计算，不调模型。
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field

from .store import Project


@dataclass
class Impact:
    chapter: str
    # 这一章确立的事实，改动会影响它们
    own_facts: list[dict] = field(default_factory=list)
    # 别的章节用了同一个 key —— 改这里必须同步改那边
    shared_keys: list[dict] = field(default_factory=list)
    # 这一章的状态
    own_states: list[dict] = field(default_factory=list)
    # 这一章埋的、收的伏笔
    debts: list[dict] = field(default_factory=list)
    # 摘要里出现了本章角色名/关键短语的后续章节
    echo_chapters: list[dict] = field(default_factory=list)
    # 建议
    actions: list[str] = field(default_factory=list)

    def to_dict(self) -> dict:
        return {
            "chapter": self.chapter,
            "own_facts": self.own_facts,
            "shared_keys": self.shared_keys,
            "own_states": self.own_states,
            "debts": self.debts,
            "echo_chapters": self.echo_chapters,
            "actions": self.actions,
            "risk": "high" if self.shared_keys or self.echo_chapters else "low",
        }


def analyze(project: Project, chapter_id: str) -> Impact:
    chapter = project.chapter(chapter_id)
    if chapter is None:
        raise KeyError(chapter_id)

    out = Impact(chapter=chapter_id)

    # 1. 本章确立的事实
    own = [f for f in project.facts if f.chapter == chapter_id]
    out.own_facts = [{"key": f.key, "value": f.value, "entity": f.entity} for f in own]

    # 2. 别的章节用了同一批 key —— 这是最危险的一类
    keys = {f.key for f in own}
    if keys:
        by_key: dict[str, list] = {}
        for f in project.facts:
            if f.key in keys and f.chapter != chapter_id:
                by_key.setdefault(f.key, []).append(f)
        for key, items in by_key.items():
            mine = next((f for f in own if f.key == key), None)
            out.shared_keys.append({
                "key": key,
                "here": mine.value if mine else "",
                "elsewhere": [{"chapter": i.chapter, "value": i.value} for i in items],
            })

    # 3. 本章的角色状态
    out.own_states = [
        {"character": s.character, "location": s.location, "condition": s.condition}
        for s in project.states if s.chapter == chapter_id
    ]

    # 4. 伏笔：本章埋的和收的
    for d in project.debts:
        if d.planted == chapter_id or d.resolved == chapter_id or d.due == chapter_id:
            role = ("埋" if d.planted == chapter_id
                    else "收" if d.resolved == chapter_id else "计划回收")
            out.debts.append({"id": d.id, "name": d.name, "role": role})

    # 5. 回声：后续章节复述了本章的**具体内容**。
    #
    # 第一版把主角名也算进去，结果每章都命中（主角当然每章都在），
    # 15 个回声章节等于没说。改成只认具体名词：非主角的配角名、
    # 事实里的专名性短语。主角名一律不作为信号。
    # 人名一律不作为信号 —— 主角每章都在，常驻配角也差不多。
    # 真正能定位「这一处改了会影响哪里」的，是具体细节：专名、数字、特殊物件。
    all_names = {c.name for c in project.characters}

    # 用「数字 + 专名」当锚点，不用整句。
    # 「左手腕缝了九针」整句在别处会被写成「缝了九针的事」，整句匹配必失败；
    # 但「九针」「报刊亭」这种是不会变的。
    from .facts import _NUM, _PLACE

    sig_words: set[str] = set()
    for f in own:
        value = f.value or ""
        for piece in re.split(r"[，。、；：,;]", value):
            piece = piece.strip()
            if not piece or any(n in piece for n in all_names):
                continue
            for anchor in _NUM.findall(piece):
                if len(anchor) >= 2:
                    sig_words.add(anchor)
            for anchor in _PLACE.findall(piece):
                if 2 <= len(anchor) <= 8 and not any(n in anchor for n in all_names):
                    sig_words.add(anchor)
    # 在后续章节的**正文**里找字面出现，不是在摘要里。
    # 摘要是重写的，措辞对不上；正文包含才是真的复述过。
    from . import store

    for later in project.ordered():
        if later.order <= chapter.order:
            continue
        try:
            body = store.read_chapter(project.id, later.id)
        except OSError:
            continue
        if not body:
            continue
        hit_words = [w for w in sig_words if w in body]
        if hit_words:
            out.echo_chapters.append({
                "chapter": later.id,
                "title": later.display,
                "hit": hit_words[:4],
            })

    # 6. 数据完整度。本章没抽过事实的话，"影响面小"是假象，必须说清楚。
    if not own and chapter.words > 200:
        out.actions.append(
            "本章还没有抽取过事实（absorb 未跑），下面的影响面不可靠 —— "
            f"先跑一次 POST /v1/projects/{{pid}}/chapters/{chapter_id}/absorb 再看"
        )

    # 7. 人话总结
    if out.shared_keys:
        out.actions.append(
            f"{len(out.shared_keys)} 个 key 在别处也用过，改这里要同步核对"
        )
    if out.echo_chapters:
        out.actions.append(
            f"{len(out.echo_chapters)} 个后续章节复述过本章内容，改完要回读"
        )
    if out.debts:
        planted = [d for d in out.debts if d["role"] == "埋"]
        if planted:
            out.actions.append(
                "本章埋了 " + "、".join(d["name"][:12] for d in planted) + "，改动要考虑回收点"
            )
    if not out.actions:
        out.actions.append("影响面小，可以放心改")

    return out
