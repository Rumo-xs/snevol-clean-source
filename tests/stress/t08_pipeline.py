"""流水线可恢复性：中途中断后重跑，不能重复建章、不能覆盖已完成内容。

不调真实模型 —— 把 Director/Architect/Writer/Critic 的调用替换成固定响应，
这样能精确控制"跑到第几步断"，跑得快且可重复。
"""

from .harness import cleanup, fresh_project


def _patch():
    """把 LLM 调用和审阅替换成固定响应。返回 (恢复函数, 关闭函数)。"""
    import snevol.agents.pipeline as pl

    orig_call = pl._call
    orig_review = pl.review_mod.review

    # 签名要跟着 _call 走：pipeline 会多传 project_id（技能包按项目加载）。
    # 早期版本没这个参数，测试直接 TypeError 被 pipeline 吞成 error 事件，
    # 表现成「一章都没建」——假故障，不是产品问题。
    async def fake_call(role, user, model, max_tokens=None, **_kw):
        if role.id == "director":
            return ('{"thread":"测试主线","chapters":['
                    '{"title":"第一章 起点","goal":"开场","beats":["甲","乙"],"turns":"局面打开"},'
                    '{"title":"第二章 转折","goal":"推进","beats":["丙"],"turns":"局面收紧"}]}')
        if role.id == "architect":
            return '{"pov":"沈砚","scenes":[{"location":"旧宅","intent":"开门","present":["沈砚"]}],"debts":[],"hooks":[]}'
        if role.id == "writer":
            return "他推开门。屋里没有人。" * 60
        return ""

    async def fake_review(project, chapter_id, text):
        return {"chapter": chapter_id, "verdict": "pass", "hard": 0, "soft": 0, "issues": []}

    pl._call = fake_call
    pl.review_mod.review = fake_review

    def restore():
        pl._call = orig_call
        pl.review_mod.review = orig_review

    return restore


async def _run(pid: str, count: int, stop_after: int | None = None) -> list[dict]:
    import snevol.agents.pipeline as pl

    events: list[dict] = []
    async for ev in pl.write_volume(pid, count, "mock/model"):
        events.append(ev)
        if stop_after is not None and len(events) >= stop_after:
            break          # 模拟中断：提前停止消费
    return events


def resume_does_not_duplicate():
    """跑两次同一条流水线，章节数不能翻倍。"""
    import asyncio

    pid = fresh_project("流水线续跑")
    restore = _patch()
    try:
        asyncio.run(_run(pid, 2))
        from snevol.project import store
        first = len(store.get(pid).chapters)

        asyncio.run(_run(pid, 2))
        second = len(store.get(pid).chapters)
        skipped = [e for e in asyncio.run(_run(pid, 2)) if e.get("type") == "chapter_skipped"]
    finally:
        restore()

    cleanup(pid)
    assert first == 2, f"首次应建 2 章，实际 {first}"
    assert second == 2, f"重跑后变成 {second} 章（重复建章）"
    assert len(skipped) == 2, f"重跑应跳过 2 章，实际跳过 {len(skipped)}"
    return f"首次 {first} 章，重跑仍 {second} 章，跳过 {len(skipped)}"


def interrupted_then_resume():
    """跑到一半停掉，续跑补齐剩余章节，不覆盖已完成的。"""
    import asyncio

    pid = fresh_project("流水线中断")
    restore = _patch()
    try:
        # 只消费到第一章写完就停
        asyncio.run(_run(pid, 2, stop_after=12))
        from snevol.project import store
        mid = store.get(pid)
        done_mid = [c for c in mid.chapters if c.words > 200]
        first_body = store.read_chapter(pid, done_mid[0].id) if done_mid else ""

        # 续跑
        asyncio.run(_run(pid, 2))
        final = store.get(pid)
        done_final = [c for c in final.chapters if c.words > 200]
        first_body_after = store.read_chapter(pid, done_mid[0].id) if done_mid else ""
    finally:
        restore()

    cleanup(pid)
    assert len(done_final) >= 2, f"续跑后只完成 {len(done_final)} 章"
    assert first_body == first_body_after, "续跑把已完成的第一章覆盖了"
    return f"中断时 {len(done_mid)} 章 → 续跑后 {len(done_final)} 章，首章未被覆盖"


def empty_chapter_reused():
    """上次中断留下的空章要被复用，不是再新建一个。"""
    import asyncio

    from snevol.project import store

    pid = fresh_project("空章复用")
    store.add_chapter(pid, "第一章 起点")     # 预置一个空章
    restore = _patch()
    try:
        asyncio.run(_run(pid, 1))
        chapters = store.get(pid).chapters
        by_title = [c for c in chapters if c.title == "第一章 起点"]
        filled = [c for c in by_title if c.words > 200]
    finally:
        restore()

    cleanup(pid)
    assert len(by_title) == 1, f"同名章节有 {len(by_title)} 个（应当复用）"
    assert filled, "复用的空章没有被写入内容"
    return "复用并写满"


CASES = [
    ("重跑不重复建章", resume_does_not_duplicate),
    ("中断后续跑", interrupted_then_resume),
    ("空章被复用", empty_chapter_reused),
]
