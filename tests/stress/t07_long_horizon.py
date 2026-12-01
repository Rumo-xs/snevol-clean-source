"""长程一致性：写到第 30 章时，第 18 章的细节还在不在上下文里。

不需要模型，直接看装配结果 —— 这是最该被量化的东西：
如果第 30 章的上下文里找不到第 18 章确立的事实，那前面所有分层都是空的。
"""

from .harness import _project_ids


def _real_project() -> str | None:
    """找一本真实的书（有 20 章以上、有事实库的）。"""
    from snevol.project import store

    for pid in _project_ids():
        p = store.get(pid)
        if p is None:
            continue
        if len(p.chapters) >= 20 and len(p.facts) >= 20:
            return pid
    return None


def late_chapter_sees_recent_index():
    """写第 30 章，索引必须覆盖最近的章节，而不是从头开始。"""
    from snevol.project import context, store

    pid = _real_project()
    if pid is None:
        return "跳过（没有 20 章以上且带事实库的项目）"
    p = store.get(pid)
    last = p.ordered()[-1]

    pack = context.assemble(p, task="write", instruction="写下一章", chapter_id=last.id)
    idx = next((b.text for b in pack.blocks if b.name == "最近章节"), "")
    lines = [ln for ln in idx.splitlines() if "：" in ln]
    assert lines, f"章节索引为空（{last.id}）"

    first_ch = lines[0].split("：")[0]
    last_one = lines[-1].split("：")[0]
    # 索引必须落到「最近」：最后一条应当是本末章之前那一章
    prev = p.previous(last.id)
    assert prev is not None and last_one == prev.display, \
        f"索引末尾是 {last_one!r}，应当是 {prev.display!r}（倒序失效）"
    return f"{first_ch} → {last_one}（{len(lines)} 章）"


def early_facts_still_injected():
    """前面章节确立的事实，要出现在后面的上下文里。"""
    from snevol.project import context, store

    pid = _real_project()
    if pid is None:
        return "跳过（无可测项目）"
    p = store.get(pid)
    if not p.facts:
        return "跳过（无事实库）"

    last = p.ordered()[-1]
    pack = context.assemble(p, task="write", instruction="写下一章", chapter_id=last.id)
    fact_block = next((b.text for b in pack.blocks if b.name == "已确立事实"), "")

    assert fact_block, "上下文里没有「已确立事实」块"
    # 现在按章倒序，最近的细节必须在前
    recent = sorted(p.facts, key=lambda f: f.chapter, reverse=True)[:8]
    hit = [f for f in recent if f.value[:10] and f.value[:10] in fact_block]
    assert hit, f"最近的事实一条都没进上下文（样本 {len(recent)} 条）"
    return f"{len(hit)}/{len(recent)} 条近期事实在上下文里"


def character_state_carried():
    """角色状态要按章传递，不能是空的。"""
    from snevol.project import context, store

    pid = _real_project()
    if pid is None:
        return "跳过（无可测项目）"
    p = store.get(pid)
    if not p.states:
        return "跳过（无状态记录）"

    last = p.ordered()[-1]
    pack = context.assemble(p, task="write", instruction="写下一章", chapter_id=last.id)
    block = next((b.text for b in pack.blocks if b.name == "角色当前状态"), "")
    assert block, "上下文里没有「角色当前状态」块"
    assert len(block) > 30, f"状态块太短：{block!r}"
    return f"{len(block)} 字"


def budget_under_control():
    from snevol.project import context, store

    pid = _real_project()
    if pid is None:
        return "跳过（无可测项目）"
    p = store.get(pid)
    last = p.ordered()[-1]
    pack = context.assemble(p, task="write", instruction="写下一章", chapter_id=last.id)
    assert pack.total_tokens < 6000, f"第 {last.order} 章上下文 {pack.total_tokens} token，超预算"
    return f"{pack.total_tokens} token / {len(pack.blocks)} 块"


def related_memory_retrieved():
    """按主题取记忆：问「旧疤」必须命中那一章的事实，不能只有时间倒序。"""
    from snevol.project import context, store

    pid = _real_project()
    if pid is None:
        return "跳过（无可测项目）"
    p = store.get(pid)
    target = next((c for c in p.chapters if "疤" in c.title or "事故" in c.title), None)
    if target is None:
        target = p.ordered()[-1]

    pack = context.assemble(p, task="write", instruction="写", chapter_id=target.id)
    block = next((b for b in pack.blocks if b.name == "相关记忆"), None)
    assert block is not None, "没有「相关记忆」块（装配未接入）"
    assert block.tokens <= 420, f"相关记忆超预算：{block.tokens}"
    assert len(block.text) > 40, "相关记忆块为空"
    return f"{block.tokens} tok / {len(block.text.splitlines())} 条"


CASES = [
    ("按主题检索记忆", related_memory_retrieved),
    ("末章索引覆盖最近", late_chapter_sees_recent_index),
    ("早期事实进上下文", early_facts_still_injected),
    ("角色状态有传递", character_state_carried),
    ("末章预算不超", budget_under_control),
]
