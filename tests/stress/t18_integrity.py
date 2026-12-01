"""书库体检与修复：把盘上的书和目录里记的书对账。

这一轮验的是**新功能本身**，也是前面几轮里那些「坏了会怎样」的收口：
t16 证明坏了不崩，这里证明坏了能**被发现并修好**，而且不擅自删用户的东西。
"""

from __future__ import annotations

import json

from .harness import cleanup, fresh_project


def _root(pid: str):
    from snevol.project import store

    return store.PROJECTS_DIR / pid


def _codes(row) -> set[str]:
    return {i["code"] for i in row["issues"]}


def clean_library_is_quiet():
    """刚建的书不该有任何体检项（否则这套体检察言观色就没人看了）。"""
    from snevol.project import integrity, store

    pid = fresh_project("体检-干净")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "正文" * 300)
    row = integrity.scan_project(pid)
    cleanup(pid)
    assert row["issues"] == [], f"干净书报了问题：{row['issues']}"
    assert row["chapters"] == 1
    return f"0 问题，{row['chapters']} 章 {row['words']} 字"


def detect_all_common_damage():
    """四种常见损坏要能一次全查出来。"""
    from snevol.project import integrity, store

    pid = fresh_project("体检-全坏")
    keep = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, keep.id, "正文" * 200)
    gone = store.add_chapter(pid, "第二章")
    store.write_chapter(pid, gone.id, "正文" * 200)

    root = _root(pid)
    (root / "chapters" / f"{gone.id}.md").unlink()                 # ① 正文丢失
    (root / "chapters" / "ch077.md").write_text("删章残留", encoding="utf-8")  # ② 孤儿
    with store.transaction(pid) as p:
        p.chapter(keep.id).words = 99999                            # ③ 字数对不上
        p.facts.append(store.Fact(key="陈屿.疤", value="九针", chapter="ch099"))  # ④ 悬空事实

    row = integrity.scan_project(pid)
    codes = _codes(row)
    cleanup(pid)
    expected = {"chapter_file_missing", "orphan_chapter_file", "words_mismatch",
                "dangling_facts"}
    missing = expected - codes
    assert not missing, f"漏检：{missing}；实际 {sorted(codes)}"
    return f"检出 {len(codes)} 类：{sorted(codes)}"


def repair_fixes_them():
    """修完复扫必须干净，且孤儿文件要还在（挪走不是删掉）。"""
    from snevol.project import integrity, store

    pid = fresh_project("体检-修复")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "正文" * 200)
    lost = store.add_chapter(pid, "第二章")
    root = _root(pid)
    (root / "chapters" / f"{lost.id}.md").unlink()
    orphan = root / "chapters" / "ch088.md"
    orphan.write_text("删章残留的内容", encoding="utf-8")
    with store.transaction(pid) as p:
        p.chapter(ch.id).words = 12345
        p.facts.append(store.Fact(key="x", value="y", chapter="ch099"))
        p.states.append(store.CharState(character="陈屿", chapter="ch099"))

    result = integrity.repair_project(pid)
    after = integrity.scan_project(pid)
    orphan_dir = root / "chapters" / "_orphan"
    moved = list(orphan_dir.glob("*.md")) if orphan_dir.exists() else []
    recreated = (root / "chapters" / f"{lost.id}.md").exists()
    row_words = {c.id: c.words for c in store.get(pid).chapters}
    real = len("".join(store.read_chapter(pid, ch.id).split()))
    cleanup(pid)

    assert result["ok"], f"修复失败：{result}"
    assert after["issues"] == [], f"修完还有问题：{after['issues']}"
    assert moved, "孤儿正文被删了（必须只挪不删）"
    assert recreated, "缺失的正文章节没有补建空文件"
    assert row_words[ch.id] == real and real > 0, \
        f"字数没重算：{row_words[ch.id]} != {real}"
    return f"{len(result['fixed'])} 项修复，孤儿已移至 _orphan/"


def restore_from_backup():
    """project.json 被写坏但 .bak 是好的：能从备份恢复，坏文件留证。"""
    from snevol.project import integrity, store

    pid = fresh_project("体检-备份恢复")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "正文" * 300)          # 这一步会写出 .bak

    root = _root(pid)
    assert (root / store.BACKUP_NAME).exists(), "保存后没有生成 .bak"
    (root / "project.json").write_bytes(b"{ broken")

    broken_before = store.get(pid)
    result = integrity.repair_project(pid)
    restored = store.get(pid)
    quarantined = list(root.glob("project.json.corrupt-*"))
    cleanup(pid)

    assert broken_before is None, "坏文件竟然能读"
    assert result["ok"], f"备份恢复失败：{result}"
    assert restored is not None and restored.title == "体检-备份恢复", "没恢复出项目"
    assert quarantined, "坏文件没有留证"
    return f"已恢复，坏文件 {quarantined[0].name}"


def unrecoverable_is_reported():
    """project.json 和 .bak 都没了：要明确说「救不了」，不能假装修好了。"""
    from snevol.project import integrity

    pid = fresh_project("体检-没救")
    root = _root(pid)
    (root / "project.json").unlink()
    bak = root / "project.json.bak"
    if bak.exists():
        bak.unlink()

    result = integrity.repair_project(pid)
    scan = integrity.scan_project(pid)
    cleanup(pid)
    assert not result["ok"], f"没救的书报了成功：{result}"
    assert "unrecoverable" in {f["code"] for f in result["fixed"]}
    assert not scan["readable"]
    return "明确报不可恢复"


def whole_library_scan():
    """整库扫描：多本书一起扫，摘要数字对得上，坏书不拖垮别的书。"""
    from snevol.project import integrity, store

    good = []
    for i in range(3):
        pid = fresh_project(f"体检-库{i}")
        ch = store.add_chapter(pid, "第一章")
        store.write_chapter(pid, ch.id, "正文" * 250)
        good.append(pid)
    broken = fresh_project("体检-库坏")
    (_root(broken) / "project.json").write_bytes(b"not json")

    out = integrity.scan()
    ids = {r["project_id"] for r in out["projects"]}
    for pid in good + [broken]:
        cleanup(pid)

    assert set(good) <= ids, "整库扫描漏了干净书"
    assert broken in ids, "坏书没被扫到（会被静默忽略）"
    assert out["summary"]["unreadable"] >= 1, "摘要没统计坏书"
    assert out["summary"]["projects"] >= 4
    return f"{out['summary']}"


CASES = [
    ("干净库无噪音", clean_library_is_quiet),
    ("四类损坏全检出", detect_all_common_damage),
    ("修复后复扫干净", repair_fixes_them),
    ("从备份恢复", restore_from_backup),
    ("不可恢复要明说", unrecoverable_is_reported),
    ("整库扫描", whole_library_scan),
]
