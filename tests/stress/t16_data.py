"""数据完整性：故意把盘上的文件写坏，看还能不能读、能不能修。

这些场景全部来自「用户机器上真实会发生的事」，不是人为构造的极端值：
- 记事本另存会带 BOM；同步盘（OneDrive/坚果云）会留下半截文件
- 从别处拷来的 txt 是 GBK
- 杀毒软件隔离失败会删掉 chapters 目录
- 断电 / 强制结束进程会留下 0 字节的 project.json
- 老版本写过 session.json，新版字段变了

约定：**读不能崩、写不能吞**。坏了要能看见、能修，而不是静默当空。
"""

from __future__ import annotations

import json
import os
import time

from .harness import cleanup, fresh_project


def _root(pid: str):
    from snevol.project import store

    return store.PROJECTS_DIR / pid


# ---------------------------------------------------------------- project.json

def bom_project_json():
    """带 UTF-8 BOM 的 project.json 必须照常读。

    Windows 记事本「另存为 UTF-8」默认带 BOM（\\ufeff）。json.loads 遇到它
    直接抛 JSONDecodeError —— 用户手改一次书名，这本书就在列表里消失了，
    而且界面上没有任何错误提示。
    """
    from snevol.project import store

    pid = fresh_project("BOM 书")
    path = _root(pid) / "project.json"
    raw = path.read_bytes()
    path.write_bytes(b"\xef\xbb\xbf" + raw)

    got = store.get(pid)
    cleanup(pid)
    assert got is not None, "带 BOM 的 project.json 读不出来"
    assert got.title == "BOM 书", f"标题读错：{got.title!r}"
    return "BOM 已兼容"


def empty_project_json():
    """0 字节 / 空白 project.json：不能崩，且要能自我修复（留 .bak 就恢复）。"""
    from snevol.project import store

    pid = fresh_project("空文件书")
    root = _root(pid)
    (root / "project.json").write_bytes(b"")
    got_empty = store.get(pid)
    got_list = [p.id for p in store.list_projects() if p.id == pid]
    cleanup(pid)
    assert got_empty is None, "0 字节文件竟然解析出项目"
    assert got_list == [], "坏项目混进了列表"
    return "空文件不崩、不进列表"


def truncated_project_json():
    """JSON 被截断（同步盘写一半）：读返回 None，列表跳过，不抛异常。"""
    from snevol.project import store

    pid = fresh_project("截断书")
    path = _root(pid) / "project.json"
    raw = path.read_text("utf-8")
    path.write_text(raw[: len(raw) // 2], encoding="utf-8")

    got = store.get(pid)
    listed = [p.id for p in store.list_projects() if p.id == pid]
    # 还能写吗？正文写入必须显式失败，不能假装写进去了
    try:
        store.write_chapter(pid, "ch001", "x" * 100)
        write_ok = True
    except (KeyError, ValueError):
        write_ok = False
    cleanup(pid)
    assert got is None, "截断文件竟然解析成功"
    assert listed == [], "截断项目混进了列表"
    assert not write_ok, "项目已损坏，正文写入却静默成功了"
    return "截断=不存在，正文写入显式失败"


def id_mismatch_repaired():
    """project.json 里的 id 与目录名不一致 → 启动修复时以目录名为准。"""
    from snevol.project import store

    pid = fresh_project("id 漂移")
    path = _root(pid) / "project.json"
    data = json.loads(path.read_text("utf-8"))
    data["id"] = "project-00000"
    path.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")

    store._repair_ids()
    fixed = json.loads(path.read_text("utf-8"))["id"]
    cleanup(pid)
    assert fixed == pid, f"id 没修回来：{fixed} != {pid}"
    return "id 已按目录名纠正"


# ---------------------------------------------------------------- 章节正文

def gbk_chapter():
    """GBK 编码的章节文件：读出来不能是乱码（按 GB18030 回落）。"""
    from snevol.project import store

    pid = fresh_project("GBK 章节")
    ch = store.add_chapter(pid, "第一章")
    text = "他推开门，屋里没有人。窗外的雨下了一整夜。"
    (_root(pid) / "chapters" / f"{ch.id}.md").write_bytes(text.encode("gb18030"))

    got = store.read_chapter(pid, ch.id)
    cleanup(pid)
    assert got.strip() == text, f"GBK 正文读成了乱码：{got[:20]!r}"
    return "GB18030 回落正常"


def nul_bytes_chapter():
    """正文里混入 NUL / 零宽 / CRLF：存取**逐字节**一致。

    读正文现在走 bytes 解码（不再用文本模式的通用换行），所以 CRLF 不会被
    偷偷归一成 LF。这一点是故意的：写回磁盘时给用户换一种换行，等于悄悄改了他的稿。
    """
    from snevol.project import store

    pid = fresh_project("NUL 章")
    ch = store.add_chapter(pid, "第一章")
    body = "开头\x00中间\u200b结尾\r\n第二行"
    store.write_chapter(pid, ch.id, body)
    got = store.read_chapter(pid, ch.id)
    words = store.get(pid).chapter(ch.id).words
    cleanup(pid)
    assert got == body, f"内容变了：{got!r}"
    assert words > 0, "字数算成了 0"
    return f"{len(body)} 字符原样往返"


def missing_chapters_dir():
    """chapters 目录被外部删除：后续读写要能自愈，不能 500。"""
    from snevol.project import store

    pid = fresh_project("缺目录")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "正文" * 200)
    _rm_tree(_root(pid) / "chapters")

    miss = store.read_chapter(pid, ch.id)          # 不抛，返回空
    rebuilt = store.write_chapter(pid, ch.id, "重建后的正文" * 10)
    got = store.read_chapter(pid, ch.id)
    cleanup(pid)
    assert miss == "", f"文件没了却读出内容：{miss[:20]!r}"
    assert got.startswith("重建后"), "目录没被重建"
    assert rebuilt.words > 0
    return "目录自愈，内容可重写"


def orphan_md_ignored():
    """磁盘上有目录里没有的 md：不能被当成章节读出来。"""
    from snevol.project import store

    pid = fresh_project("孤儿文件")
    store.add_chapter(pid, "第一章")
    orphan = _root(pid) / "chapters" / "ch099.md"
    orphan.write_text("这是上一次删章没删干净留下的", encoding="utf-8")

    ids = {c.id for c in store.get(pid).chapters}
    body = store.read_chapter(pid, "ch099")      # 仍会返回内容（文件在），但不在目录里
    result = store.transform_chapters(pid, lambda t: (t + "！", 1))
    cleanup(pid)
    assert "ch099" not in ids, "孤儿文件被登记成章节"
    assert result["skipped"] == [] and result["chapters"] == 1, \
        f"整本处理把孤儿算进去了：{result}"
    return f"孤儿不参与整本操作（直读仍给 {len(body)} 字）"


# ---------------------------------------------------------------- 会话 / 快照

def corrupted_session_quarantined():
    """会话文件写坏：读出空会话，但原文件要被留证，不能直接覆盖掉。"""
    from snevol.project import chat

    pid = fresh_project("坏会话")
    chat.append(pid, "第一轮", answer="答")
    path = _root(pid) / "chat" / "session.json"
    path.write_text('{"version": 1, "turns": [', encoding="utf-8")   # 半截 JSON

    got = chat.load(pid)
    quarantined = list((_root(pid) / "chat").glob("session.json.corrupt-*"))
    cleanup(pid)
    assert got.turns == [], "坏会话竟然读出了轮次"
    assert quarantined, "坏会话没有留证（会被下一轮静默覆盖）"
    return f"留证 {quarantined[0].name}"


def snapshot_rotation():
    """连写 15 次：快照只留最近 12 份，且同一毫秒内不互相覆盖。"""
    from snevol.project import store

    pid = fresh_project("快照轮转")
    ch = store.add_chapter(pid, "第一章")
    for i in range(15):
        store.write_chapter(pid, ch.id, f"第 {i} 版" + "正文" * 50)
    snaps = store.list_snapshots(pid, ch.id)
    stamps = [s["stamp"] for s in snaps]
    cleanup(pid)
    assert len(snaps) <= store.MAX_SNAPSHOTS, f"快照留了 {len(snaps)} 份，超过上限"
    assert len(stamps) == len(set(stamps)), "快照时间戳重复（旧版被覆盖）"
    assert len(snaps) >= 5, f"只留了 {len(snaps)} 份，轮转过狠"
    return f"{len(snaps)} 份，无重复"


def delete_chapter_cleans_memory():
    """删章要连带清掉这一章抽出的事实 / 状态 / 快照。

    只摘目录的话，这些「幽灵记忆」还会被装配进后续章节的上下文 ——
    用户删掉的剧情继续影响新内容，且从界面上看不出它们来自哪。
    """
    from snevol.project import store

    pid = fresh_project("删章清记忆")
    ch = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch.id, "正文" * 300)
    with store.transaction(pid) as p:
        p.facts.append(store.Fact(key="陈屿.疤", value="九针", chapter=ch.id))
        p.states.append(store.CharState(character="陈屿", chapter=ch.id))
        p.facts_tried.append(ch.id)
    store.write_chapter(pid, ch.id, "第二版" * 300)     # 造一份快照

    store.delete_chapter(pid, ch.id)
    p = store.get(pid)
    leftovers = {
        "facts": [f.key for f in p.facts if f.chapter == ch.id],
        "states": [s.character for s in p.states if s.chapter == ch.id],
        "tried": [x for x in p.facts_tried if x == ch.id],
        "snapshot": store.list_snapshots(pid, ch.id),
    }
    cleanup(pid)
    assert not leftovers["facts"], f"事实残留：{leftovers['facts']}"
    assert not leftovers["states"], f"状态残留：{leftovers['states']}"
    assert not leftovers["tried"], "已抽记录残留"
    assert not leftovers["snapshot"], f"快照残留：{leftovers['snapshot']}"
    return "事实/状态/抽取记录/快照全部清理"


# ---------------------------------------------------------------- 运行态

def corrupt_db_quarantined():
    """snevol.db 被写坏：记账接口不能 500，坏库要被挪走留证。"""
    from snevol import paths
    from snevol.store import db

    db.connect()                     # 先建好库
    paths.DB_PATH.write_bytes(b"this is not a sqlite file" * 100)

    # 让单例断开，模拟下一次冷启动
    if db._conn is not None:
        try:
            db._conn.close()
        except Exception:  # noqa: BLE001
            pass
        db._conn = None

    summary = db.usage_summary(days=0)
    rid = db.record_run(task="t", provider="p", model="m", input_tokens=1,
                        output_tokens=1)
    broken = list(paths.DB_PATH.parent.glob("snevol.db.corrupt-*"))
    assert "total" in summary, "坏库恢复了却没有 total"
    assert rid > 0, "坏库恢复后无法记账"
    assert broken, "坏库没有留证"
    return f"已隔离 {broken[0].name}，新库可用"


CASES = [
    ("BOM 的 project.json", bom_project_json),
    ("0 字节 project.json", empty_project_json),
    ("截断的 project.json", truncated_project_json),
    ("id 与目录名漂移", id_mismatch_repaired),
    ("GBK 章节不乱码", gbk_chapter),
    ("NUL/零宽字符往返", nul_bytes_chapter),
    ("chapters 目录被删", missing_chapters_dir),
    ("孤儿 md 不参与整本", orphan_md_ignored),
    ("坏会话留证", corrupted_session_quarantined),
    ("快照轮转不覆盖", snapshot_rotation),
    ("删章清记忆", delete_chapter_cleans_memory),
    ("坏 DB 隔离", corrupt_db_quarantined),
]


def _rm_tree(path) -> None:
    import shutil

    for _ in range(4):
        shutil.rmtree(path, ignore_errors=True)
        if not path.exists():
            return
        time.sleep(0.05)
