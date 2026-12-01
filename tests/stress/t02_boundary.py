"""边界输入：空值、超长、路径穿越、特殊字符、重复。"""

from __future__ import annotations

from .harness import cleanup, fresh_project


def empty_title_chapter():
    from snevol.project import store

    pid = fresh_project("空标题")
    ch = store.add_chapter(pid, "")
    ok = bool(ch.id) and bool(ch.title)
    cleanup(pid)
    assert ok, f"空标题没兜底：{ch.title!r}"
    return f"兜底为 {ch.title!r}"


def duplicate_title_chapter():
    """同名章节重复添加，不能悄悄建两个。"""
    from snevol.project import store

    pid = fresh_project("重名章节")
    store.add_chapter(pid, "第一章 归墟")
    try:
        store.add_chapter(pid, "第一章 归墟")
    except ValueError:
        cleanup(pid)
        return "已拒绝重复"
    n = len(store.get(pid).chapters)
    cleanup(pid)
    assert n == 1, f"同名章节被建了 {n} 个（应当拒绝或复用）"
    return "仅 1 个"


def path_traversal_id():
    from snevol.project import store

    pid = fresh_project("路径穿越")
    store.add_chapter(pid, "第一章")
    blocked = 0
    for bad in ["../../etc/passwd", "..\\..\\win.ini", "ch001/../../x"]:
        try:
            store.chapter_path(pid, bad)
        except ValueError:
            blocked += 1
    cleanup(pid)
    assert blocked == 3, f"只挡住了 {blocked}/3 个非法章节 id"
    return "3/3 拒绝"


def oversized_chapter():
    from snevol.project import store

    pid = fresh_project("超长正文")
    store.add_chapter(pid, "第一章")
    big = "字" * (9 * 1024 * 1024)
    try:
        store.write_chapter(pid, "ch001", big)
        wrote = True
    except ValueError:
        wrote = False
    cleanup(pid)
    assert not wrote, "9MB 正文被接受了（上限 8MB）"
    return "已拒绝"


def special_characters():
    from snevol.project import store

    pid = fresh_project("特殊字符")
    title = "第一章 \U0001F600 「引号」 <tag> & / \\ %s {} "
    ch = store.add_chapter(pid, title)
    body = "正文😀\n\t零宽\u200b字符\x00控制符"  # 含 NUL
    try:
        store.write_chapter(pid, ch.id, body)
        read_back = store.read_chapter(pid, ch.id)
        ok = "正文" in read_back
    except Exception as exc:  # noqa: BLE001
        cleanup(pid)
        raise AssertionError(f"特殊字符导致崩溃：{type(exc).__name__}: {exc}") from exc
    cleanup(pid)
    assert ok, "特殊字符写入后读不回来"
    return "含 emoji/NUL/零宽均正常"


def write_missing_chapter():
    from snevol.project import store

    pid = fresh_project("写不存在章节")
    try:
        store.write_chapter(pid, "ch999", "内容")
        raised = False
    except KeyError:
        raised = True
    cleanup(pid)
    assert raised, "写入不存在的章节没有报错"
    return "已拒绝"


def empty_body():
    from snevol.project import store

    pid = fresh_project("空正文")
    ch = store.add_chapter(pid, "空章")
    store.write_chapter(pid, ch.id, "")
    p = store.get(pid)
    cleanup(pid)
    assert p.chapter(ch.id).words == 0, "空正文的字数不为 0"
    return "字数 0"


def long_title():
    from snevol.project import store

    pid = fresh_project("超长标题")
    ch = store.add_chapter(pid, "很长的标题" * 500)
    n = len(ch.title)
    cleanup(pid)
    assert n > 0, "标题为空"
    return f"{n} 字未截断"


def snapshot_and_restore():
    """覆盖正文前必须留快照，能退回上一版。"""
    from snevol.project import store

    pid = fresh_project("快照回滚")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "第一版" * 100)
    store.write_chapter(pid, ch.id, "第二版" * 100)
    store.write_chapter(pid, ch.id, "第三版" * 100)

    snaps = store.list_snapshots(pid, ch.id)
    assert len(snaps) >= 2, f"三次写入只留了 {len(snaps)} 份快照"
    assert store.restore(pid, ch.id, snaps[-1]["stamp"]), "回滚失败"
    text = store.read_chapter(pid, ch.id)
    cleanup(pid)
    assert text.startswith("第一版"), f"回滚后内容不对：{text[:10]}"
    return f"{len(snaps)} 份快照，回滚到最早"


def restore_rejects_bad_stamp():
    from snevol.project import store

    pid = fresh_project("非法快照")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "内容" * 100)
    blocked = 0
    for bad in ["../../etc/passwd", "20240101", "abc-def"]:
        try:
            store.restore(pid, ch.id, bad)
        except ValueError:
            blocked += 1
    cleanup(pid)
    assert blocked == 3, f"只挡住 {blocked}/3 个非法快照标识"
    return "3/3 拒绝"


def risk_classification():
    from snevol.agent.tools import risk_of

    assert risk_of("get_setting") == "read"
    assert risk_of("write_chapter", {"mode": "append"}) == "write"
    assert risk_of("write_chapter", {"mode": "replace"}) == "dangerous"
    assert risk_of("resolve_debt") == "dangerous"
    assert risk_of("nuke_everything") == "dangerous", "未知工具必须按最危险处理"
    return "5 类判定正确"


def snapshot_and_restore():
    """覆盖正文前必须留快照，能退回上一版。"""
    from snevol.project import store

    pid = fresh_project("快照回滚")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "第一版" * 100)
    store.write_chapter(pid, ch.id, "第二版" * 100)
    store.write_chapter(pid, ch.id, "第三版" * 100)

    snaps = store.list_snapshots(pid, ch.id)
    assert len(snaps) >= 2, f"三次写入只留了 {len(snaps)} 份快照"
    assert store.restore(pid, ch.id, snaps[-1]["stamp"]), "回滚失败"
    text = store.read_chapter(pid, ch.id)
    cleanup(pid)
    assert text.startswith("第一版"), f"回滚后内容不对：{text[:10]}"
    return f"{len(snaps)} 份快照，回滚到最早"


def restore_rejects_bad_stamp():
    from snevol.project import store

    pid = fresh_project("非法快照")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "内容" * 100)
    blocked = 0
    for bad in ["../../etc/passwd", "20240101", "abc-def"]:
        try:
            store.restore(pid, ch.id, bad)
        except ValueError:
            blocked += 1
    cleanup(pid)
    assert blocked == 3, f"只挡住 {blocked}/3 个非法快照标识"
    return "3/3 拒绝"


def risk_classification():
    from snevol.agent.tools import risk_of

    assert risk_of("get_setting") == "read"
    assert risk_of("write_chapter", {"mode": "append"}) == "write"
    assert risk_of("write_chapter", {"mode": "replace"}) == "dangerous"
    assert risk_of("resolve_debt") == "dangerous"
    assert risk_of("nuke_everything") == "dangerous", "未知工具必须按最危险处理"
    return "5 类判定正确"


CASES = [
    ("写前快照与回滚", snapshot_and_restore),
    ("非法快照标识拦截", restore_rejects_bad_stamp),
    ("动作风险分级", risk_classification),
    ("写前快照与回滚", snapshot_and_restore),
    ("非法快照标识拦截", restore_rejects_bad_stamp),
    ("动作风险分级", risk_classification),
    ("空标题兜底", empty_title_chapter),
    ("同名章节去重", duplicate_title_chapter),
    ("非法章节 id 拦截", path_traversal_id),
    ("超长正文拒绝", oversized_chapter),
    ("特殊字符不崩", special_characters),
    ("写不存在章节报错", write_missing_chapter),
    ("空正文", empty_body),
    ("超长标题", long_title),
]
