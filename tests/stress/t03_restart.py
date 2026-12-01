"""断点与恢复：中途挂掉、文件错位、状态丢失。"""

from __future__ import annotations

from .harness import cleanup, fresh_project


def resume_after_partial_write():
    """模拟生成到一半：前三章有内容，后两章空。续跑要能识别。"""
    from snevol.project import store

    pid = fresh_project("断点续跑")
    ids = [store.add_chapter(pid, f"第{i}章").id for i in range(1, 6)]
    for cid in ids[:3]:
        store.write_chapter(pid, cid, "内容" * 400)

    p = store.get(pid)
    done = [c.id for c in p.ordered() if c.words > 200]
    todo = [c.id for c in p.ordered() if c.words <= 200]
    cleanup(pid)
    assert done == ids[:3] and todo == ids[3:], f"续跑识别错：done={done} todo={todo}"
    return f"已完成 {len(done)}，待写 {len(todo)}"


def missing_body_file():
    """project.json 有记录但 md 文件被删了，不能崩。"""
    from snevol.project import store

    pid = fresh_project("正文丢失")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "原本有内容")
    store.chapter_path(pid, ch.id).unlink()

    text = store.read_chapter(pid, ch.id)
    tail = store.tail_text(pid, ch.id)
    cleanup(pid)
    assert text == "" and tail == "", f"缺失文件应返回空，实际 {text!r}"
    return "返回空串"


def orphan_chapter_file():
    """有 md 文件但 project.json 没登记，不应影响其他章节。"""
    from snevol.project import store

    pid = fresh_project("孤儿文件")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "正常内容")
    (store.chapter_path(pid, ch.id).parent / "ch999.md").write_text("野生文件", encoding="utf-8")

    p = store.get(pid)
    listed = len(p.chapters)
    text = store.read_chapter(pid, ch.id)
    cleanup(pid)
    assert listed == 1 and "正常内容" in text, "孤儿文件影响了正常章节"
    return "已忽略"


def out_of_order_chapters():
    """手动打乱 order，ordered() 必须还原成正确顺序。"""
    from snevol.project import store

    pid = fresh_project("顺序错乱")
    for i in range(1, 5):
        store.add_chapter(pid, f"第{i}章")
    with store.transaction(pid) as p:
        order = [5, 1, 4, 2]
        for c, new_order in zip(p.chapters, order):
            c.order = new_order

    p = store.get(pid)
    seq = [c.order for c in p.ordered()]
    prev = p.previous(p.ordered()[1].id)
    cleanup(pid)
    assert seq == sorted(seq), f"排序没生效：{seq}"
    assert prev is not None and prev.order == seq[0], "previous() 取错了"
    return f"顺序 {seq}"


def corrupted_project_json():
    """project.json 被写坏，get() 返回 None 而不是抛异常炸掉列表。"""
    from snevol.project import store

    pid = fresh_project("损坏项目")
    store.add_chapter(pid, "第一章")
    (store.PROJECTS_DIR / pid / "project.json").write_text("{ 坏掉的 json", encoding="utf-8")

    got = store.get(pid)
    in_list = [p.id for p in store.list_projects()]
    cleanup(pid)
    assert got is None, "损坏的项目应当返回 None"
    assert pid not in in_list, "损坏的项目不该出现在列表里"
    return "跳过损坏项"


def absorb_on_short_chapter():
    """正文太短时 absorb 应当直接返回，不写任何东西。"""
    import asyncio

    from snevol.project import absorb, store

    pid = fresh_project("短章回落")
    ch = store.add_chapter(pid, "短章")
    store.write_chapter(pid, ch.id, "太短")

    r = asyncio.run(absorb.absorb(pid, ch.id))
    cleanup(pid)
    assert r.get("ok") is False, f"短章不该回落，实际 {r}"
    return r.get("reason", "")


CASES = [
    ("断点续跑识别", resume_after_partial_write),
    ("正文文件丢失", missing_body_file),
    ("孤儿 md 文件", orphan_chapter_file),
    ("章节顺序错乱", out_of_order_chapters),
    ("项目文件损坏", corrupted_project_json),
    ("短章跳过回落", absorb_on_short_chapter),
]
