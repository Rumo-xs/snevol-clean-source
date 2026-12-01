"""记忆时效：正文改了之后，旧事实必须能被认出是过期的。"""

from .harness import cleanup, fresh_project


def _build() -> tuple[str, str]:
    from snevol.project import store

    pid = fresh_project("时效")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "他砸了玻璃，手腕缝了九针。" * 20)
    p = store.get(pid)
    h = p.chapter(ch.id).content_hash
    with store.transaction(pid) as p2:
        p2.characters = [store.Character(id="c1", name="陈屿", role="主角")]
        p2.facts = [store.Fact(key="陈屿.外形", value="缝了九针",
                               chapter=ch.id, entity="陈屿", source_hash=h)]
    return pid, ch.id


def hash_recorded_on_write():
    from snevol.project import store

    pid, cid = _build()
    p = store.get(pid)
    h = p.chapter(cid).content_hash
    cleanup(pid)
    assert h, "写入正文后没有记录指纹"
    assert len(h) == 16
    return h


def edit_marks_fact_stale():
    from snevol.project import facts, store

    pid, cid = _build()
    store.write_chapter(pid, cid, "他砸了玻璃，手腕缝了六针。" * 20)   # 改成六针
    p = store.get(pid)
    block = facts.inject_block(p, [], 500)
    cleanup(pid)
    assert "⚠" in block, f"正文改了但事实没标过期：{block[:60]}"
    assert "可能已过时" in block, "没有汇总提示"


def unchanged_stays_clean():
    """正文没动，不该乱标。"""
    from snevol.project import facts, store

    pid, cid = _build()
    store.write_chapter(pid, cid, "他砸了玻璃，手腕缝了九针。" * 20)   # 内容相同
    p = store.get(pid)
    block = facts.inject_block(p, [], 500)
    cleanup(pid)
    assert "⚠" not in block, f"内容没变却标了过期：{block[:60]}"


def review_warns_stale():
    from snevol.project import review, store

    pid, cid = _build()
    store.write_chapter(pid, cid, "他砸了玻璃，手腕缝了六针。" * 20)
    p = store.get(pid)
    issues = review._stale_issues(p, cid)
    cleanup(pid)
    assert issues, "审阅没提示事实过期"
    assert issues[0]["severity"] == "soft", "应是软提示不是硬伤"
    assert "重跑" in issues[0]["detail"] or "旧版" in issues[0]["detail"]


def empty_hash_not_stale():
    """老数据没有指纹时按未知处理，不误判为过期。"""
    from snevol.project import store

    assert store.is_stale("", "abc") is False
    assert store.is_stale("abc", "") is False
    assert store.is_stale("abc", "def") is True
    assert store.is_stale("abc", "abc") is False
    return "四种组合正确"


def whitespace_ignored():
    """只改空白不该算改动。"""
    from snevol.project import store

    a = store.content_hash("他来了。\n\n她走了。")
    b = store.content_hash("他来了。她走了。")
    assert a == b, "空白差异被当成内容改动"
    return "忽略空白"


CASES = [
    ("写入记录指纹", hash_recorded_on_write),
    ("改正文标记过期", edit_marks_fact_stale),
    ("未改不误标", unchanged_stays_clean),
    ("审阅提示过期", review_warns_stale),
    ("空指纹不误判", empty_hash_not_stale),
    ("空白不算改动", whitespace_ignored),
]
