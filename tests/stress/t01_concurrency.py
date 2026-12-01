"""并发与事务：多路同时写不能丢数据。"""

from __future__ import annotations

import threading
import time

from .harness import cleanup, fresh_project


def concurrent_character_writes():
    from snevol.project import store
    from snevol.project.store import Character

    pid = fresh_project("并发角色写")
    store.add_chapter(pid, "第一章")

    def w(i: int) -> None:
        with store.transaction(pid) as p:
            p.characters.append(Character(id=f"c{i}", name=f"并发{i}"))
            time.sleep(0.005)

    ts = [threading.Thread(target=w, args=(i,)) for i in range(8)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()

    got = len(store.get(pid).characters)
    cleanup(pid)
    assert got == 8, f"8 个并发写只剩 {got} 个"
    return "8/8 保留"


def mixed_concurrent_writes():
    from snevol.project import store
    from snevol.project.store import Character, Debt

    pid = fresh_project("混合并发写")
    store.add_chapter(pid, "第一章")

    def add_ch(i: int) -> None:
        # 每个线程用不同标题：同名章节现在会被拒绝，那是正确行为
        store.add_chapter(pid, f"并发生成章{i}")

    def add_char(i: int) -> None:
        with store.transaction(pid) as p:
            p.characters.append(Character(id=f"x{i}", name=f"混合{i}"))

    def add_debt(i: int) -> None:
        with store.transaction(pid) as p:
            p.debts.append(Debt(id=f"d{i}", name=f"伏笔{i}"))

    ts = ([threading.Thread(target=add_ch, args=(i,)) for i in range(3)]
          + [threading.Thread(target=add_char, args=(i,)) for i in range(3)]
          + [threading.Thread(target=add_debt, args=(i,)) for i in range(3)])
    for t in ts:
        t.start()
    for t in ts:
        t.join()

    p = store.get(pid)
    ch, ca, db = len(p.chapters), len(p.characters), len(p.debts)
    cleanup(pid)
    assert (ch, ca, db) == (4, 3, 3), f"期望 4/3/3，实际 {ch}/{ca}/{db}"
    return "章节4 角色3 伏笔3"


def failed_transaction_does_not_persist():
    """事务里抛异常，不能留下半截修改。"""
    from snevol.project import store
    from snevol.project.store import Character

    pid = fresh_project("事务回滚")
    store.add_chapter(pid, "第一章")
    before = len(store.get(pid).characters)

    try:
        with store.transaction(pid) as p:
            p.characters.append(Character(id="cx", name="不该留下"))
            raise RuntimeError("故意失败")
    except RuntimeError:
        pass

    after = len(store.get(pid).characters)
    cleanup(pid)
    assert after == before, f"事务失败后仍写入：{before} → {after}"
    return "未落盘"


def concurrent_read_during_write():
    """写的同时大量读，不能读到半截文件（JSON 解析失败）。"""
    from snevol.project import store
    from snevol.project.store import Character

    pid = fresh_project("读写并发")
    store.add_chapter(pid, "第一章")
    errors: list[str] = []
    stop = threading.Event()

    def reader() -> None:
        while not stop.is_set():
            try:
                p = store.get(pid)
                if p is None:
                    errors.append("读到 None")
            except Exception as exc:  # noqa: BLE001
                errors.append(f"{type(exc).__name__}: {exc}")

    def writer() -> None:
        for i in range(30):
            with store.transaction(pid) as p:
                p.characters.append(Character(id=f"r{i}", name=f"写{i}"))

    rt = threading.Thread(target=reader)
    rt.start()
    wt = threading.Thread(target=writer)
    wt.start()
    wt.join()
    stop.set()
    rt.join()

    cleanup(pid)
    assert not errors, f"并发读出错 {len(errors)} 次：{errors[:2]}"
    return "读到 0 次异常"


CASES = [
    ("并发角色写入", concurrent_character_writes),
    ("混合并发写", mixed_concurrent_writes),
    ("失败事务不落盘", failed_transaction_does_not_persist),
    ("读写并发无半截", concurrent_read_during_write),
]
