"""书库体检与修复：把「盘上的书」和「目录里记的书」对一遍账。

为什么需要这个模块：
一本书散在几十个文件里（project.json + chapters/*.md + .history + chat + knowledge）。
只要其中一样和目录对不上，用户看到的现象就会是「章节不见了」「字数不对」
「事实全是旧的」——而日志里什么都没有。之前这些情况只能靠人肉去磁盘上翻。

原则：
1. **只报告，不擅自删。** 孤儿文件挪到 chapters/_orphan/，不 unlink。
2. **修复要可解释。** 每一项修复都带 code + 人话，前端能列给用户看。
3. **读写都走 store / textio。** 这里不自己拼路径规则。

三档 level：
    error   书打不开 / 正文丢了      —— 必须让用户知道
    warn    能打开但内容对不上      —— 建议修
    info    只是不规范（顺序、快照）—— 可修可不管
"""

from __future__ import annotations

import json
import shutil
import time
from typing import Any

from .. import textio
from . import store

MAX_ISSUES_PER_PROJECT = 40


def _issue(code: str, level: str, detail: str, **extra: Any) -> dict[str, Any]:
    return {"code": code, "level": level, "detail": detail, **extra}


def _orphan_dir(root) -> Any:
    return root / "chapters" / "_orphan"


def scan_project(pid: str) -> dict[str, Any]:
    """体检一本书。不写盘。"""
    root = store.PROJECTS_DIR / pid
    issues: list[dict[str, Any]] = []

    meta_path = root / "project.json"
    project = store.get(pid)
    if project is None:
        bak = root / store.BACKUP_NAME
        level = "error"
        detail = "project.json 缺失" if not meta_path.exists() else "project.json 无法解析"
        issues.append(_issue("project_unreadable", level, detail))
        if bak.exists() and textio.read_json(bak) is not None:
            issues.append(_issue("backup_available", "info",
                                 "有可用的 project.json.bak，可以恢复"))
        return {
            "project_id": pid,
            "title": pid,
            "readable": False,
            "issues": issues,
            "chapters": 0,
            "words": 0,
        }

    chapters_dir = root / "chapters"
    if not chapters_dir.is_dir():
        issues.append(_issue("chapters_dir_missing", "error",
                             "chapters 目录不存在，正文全部不可读"))

    known = {c.id for c in project.chapters}
    on_disk = set()
    if chapters_dir.is_dir():
        for f in chapters_dir.glob("*.md"):
            if f.stem not in known:
                on_disk.add(f.stem)

    missing_md = []
    words_bad = []
    hash_bad = []
    for ch in project.chapters:
        path = chapters_dir / f"{ch.id}.md"
        if not path.exists():
            missing_md.append(ch.id)
            continue
        text = store.read_chapter(pid, ch.id)
        real_words = len("".join(text.split()))
        if ch.words != real_words:
            words_bad.append({"chapter": ch.id, "meta": ch.words, "disk": real_words})
        if ch.content_hash and ch.content_hash != store.content_hash(text):
            hash_bad.append(ch.id)

    for cid in missing_md[:MAX_ISSUES_PER_PROJECT]:
        issues.append(_issue("chapter_file_missing", "error",
                             f"{cid} 在目录里但磁盘上没有正文", chapter=cid))
    for item in words_bad[:MAX_ISSUES_PER_PROJECT]:
        issues.append(_issue("words_mismatch", "warn",
                             f"{item['chapter']} 字数记录 {item['meta']}，实际 {item['disk']}",
                             chapter=item["chapter"]))
    # 指纹对不上 = 正文被外部改过（同步盘回滚、手改 md）。
    # 这时挂在它身上的事实/状态是旧的，比字数不对严重得多。
    for cid in hash_bad[:MAX_ISSUES_PER_PROJECT]:
        issues.append(_issue("content_changed_outside", "warn",
                             f"{cid} 正文指纹与记录不符，记忆可能过期", chapter=cid))
    for cid in sorted(on_disk)[:MAX_ISSUES_PER_PROJECT]:
        issues.append(_issue("orphan_chapter_file", "warn",
                             f"{cid}.md 在磁盘上但不在章节目录里（删章残留？）",
                             chapter=cid))

    dangling_facts = sorted({f.chapter for f in project.facts if f.chapter not in known})
    dangling_states = sorted({s.chapter for s in project.states if s.chapter not in known})
    if dangling_facts:
        issues.append(_issue("dangling_facts", "warn",
                             f"{len(dangling_facts)} 章的事实挂在已删除的章节上："
                             + ", ".join(dangling_facts[:8])))
    if dangling_states:
        issues.append(_issue("dangling_states", "warn",
                             f"{len(dangling_states)} 章的角色状态挂在已删除的章节上："
                             + ", ".join(dangling_states[:8])))

    orders = [c.order for c in project.chapters]
    if len(orders) != len(set(orders)) or 0 in orders:
        issues.append(_issue("order_duplicated", "info", "章节顺序号重复或为 0"))

    overflow = []
    for ch in project.chapters:
        snaps = store.list_snapshots(pid, ch.id)
        if len(snaps) > store.MAX_SNAPSHOTS:
            overflow.append(ch.id)
    if overflow:
        issues.append(_issue("snapshot_overflow", "info",
                             f"{len(overflow)} 章的快照超过 {store.MAX_SNAPSHOTS} 份"))

    return {
        "project_id": pid,
        "title": project.title,
        "readable": True,
        "issues": issues,
        "chapters": len(project.chapters),
        "words": sum(c.words for c in project.chapters),
        "files": len(on_disk),
    }


def scan() -> dict[str, Any]:
    """体检整库。返回结构直接给 HTTP 层用。"""
    if not store.PROJECTS_DIR.exists():
        return {"ok": True, "projects": [], "summary": _summary([])}

    rows: list[dict[str, Any]] = []
    for d in sorted(store.PROJECTS_DIR.iterdir()):
        if not d.is_dir():
            continue
        if not (d / "project.json").exists() and not (d / store.BACKUP_NAME).exists():
            continue          # 不是书（比如误建的目录）
        if not store.valid_pid(d.name):
            continue
        try:
            rows.append(scan_project(d.name))
        except Exception as exc:  # noqa: BLE001 - 单本书体检失败不能拖垮整库
            rows.append({
                "project_id": d.name, "title": d.name, "readable": False,
                "chapters": 0, "words": 0,
                "issues": [_issue("scan_failed", "error",
                                  f"{type(exc).__name__}: {exc}")],
            })
    return {"ok": True, "projects": rows, "summary": _summary(rows)}


def _summary(rows: list[dict[str, Any]]) -> dict[str, Any]:
    errors = sum(1 for r in rows for i in r["issues"] if i["level"] == "error")
    warns = sum(1 for r in rows for i in r["issues"] if i["level"] == "warn")
    return {
        "projects": len(rows),
        "unreadable": sum(1 for r in rows if not r.get("readable")),
        "errors": errors,
        "warnings": warns,
        "chapters": sum(r.get("chapters", 0) for r in rows),
        "words": sum(r.get("words", 0) for r in rows),
    }


def repair_project(pid: str) -> dict[str, Any]:
    """修一本书。返回实际做了什么（不做的事情也要写出来）。"""
    root = store.PROJECTS_DIR / pid
    done: list[dict[str, Any]] = []

    # 1. project.json 坏了：先试 .bak
    if store.get(pid) is None:
        bak = root / store.BACKUP_NAME
        data = textio.read_json(bak) if bak.exists() else None
        meta = root / "project.json"
        if isinstance(data, dict):
            data["id"] = pid            # 目录名才是 id
            stamp = time.strftime("%Y%m%d-%H%M%S")
            if meta.exists():
                try:
                    meta.replace(root / f"project.json.corrupt-{stamp}")
                except OSError:
                    pass
            meta.write_text(json.dumps(data, ensure_ascii=False, indent=2),
                            encoding="utf-8")
            done.append({"code": "restored_from_backup", "level": "error",
                         "detail": "project.json 已从 .bak 恢复"})
        else:
            done.append({"code": "unrecoverable", "level": "error",
                         "detail": "project.json 与 .bak 都不可用，仅能人工恢复"})
            return {"project_id": pid, "fixed": done, "ok": False}

    project = store.get(pid)
    if project is None:
        return {"project_id": pid, "fixed": done, "ok": False}

    # 2. chapters 目录
    chapters_dir = root / "chapters"
    if not chapters_dir.is_dir():
        chapters_dir.mkdir(parents=True, exist_ok=True)
        done.append({"code": "chapters_dir_created", "level": "error",
                     "detail": "已重建 chapters 目录"})

    # 3. 丢失的正文：建空文件，让「这一章是空的」可见，而不是让界面 404
    missing = [c.id for c in project.chapters
               if not (chapters_dir / f"{c.id}.md").exists()]
    for cid in missing:
        try:
            (chapters_dir / f"{cid}.md").write_text("", encoding="utf-8")
        except OSError:
            continue
    if missing:
        done.append({"code": "chapter_file_recreated", "level": "error",
                     "detail": f"{len(missing)} 章正文缺失，已建空文件："
                               + ", ".join(missing[:8]) + "（原内容无法恢复）"})

    # 4. 孤儿文件挪走（不删）
    known = {c.id for c in project.chapters}
    orphans = [f for f in chapters_dir.glob("*.md") if f.stem not in known]
    if orphans:
        target = _orphan_dir(root)
        target.mkdir(parents=True, exist_ok=True)
        moved = 0
        for f in orphans:
            try:
                shutil.move(str(f), str(target / f.name))
                moved += 1
            except OSError:
                pass
        if moved:
            done.append({"code": "orphan_moved", "level": "warn",
                         "detail": f"{moved} 个孤儿正文已挪到 chapters/_orphan/"})

    # 5. 字数 / 指纹重算；悬空记忆清理；顺序重排
    changed = {"words": 0, "hash": 0, "facts": 0, "states": 0, "order": 0}
    with store.transaction(pid) as p:
        for ch in p.chapters:
            text = store.read_chapter(pid, ch.id)
            real = len("".join(text.split()))
            if ch.words != real:
                ch.words = real
                changed["words"] += 1
            h = store.content_hash(text)
            if ch.content_hash and ch.content_hash != h:
                ch.content_hash = h
                changed["hash"] += 1
        valid = {c.id for c in p.chapters}
        before = len(p.facts)
        p.facts = [f for f in p.facts if f.chapter in valid]
        changed["facts"] = before - len(p.facts)
        before = len(p.states)
        p.states = [s for s in p.states if s.chapter in valid]
        changed["states"] = before - len(p.states)
        p.facts_tried = [x for x in p.facts_tried if x in valid]
        seq = p.ordered()
        if [c.order for c in seq] != list(range(1, len(seq) + 1)):
            for i, ch in enumerate(seq, 1):
                ch.order = i
            changed["order"] = len(seq)

    for key, label in (("words", "章字数按磁盘重算"), ("hash", "正文指纹重算"),
                       ("facts", "悬空事实清理"), ("states", "悬空状态清理"),
                       ("order", "章节顺序重排")):
        if changed[key]:
            done.append({"code": f"{key}_fixed", "level": "warn",
                         "detail": f"{changed[key]} 项：{label}"})

    # 6. 快照修剪
    pruned = 0
    for ch in project.chapters:
        d = store.history_dir(pid, ch.id)
        if not d.exists():
            continue
        files = sorted(d.glob("*.md"), key=lambda f: f.name)
        for old in files[:-store.MAX_SNAPSHOTS]:
            try:
                old.unlink()
                pruned += 1
            except OSError:
                pass
    if pruned:
        done.append({"code": "snapshot_pruned", "level": "info",
                     "detail": f"删除 {pruned} 份超出上限的旧快照"})

    return {"project_id": pid, "ok": True, "fixed": done,
            "issues_after": len(scan_project(pid)["issues"])}


def repair() -> dict[str, Any]:
    """整库修复。先扫，再逐本修，最后复扫给结论。"""
    before = scan()
    store._repair_ids()
    results = []
    for row in before["projects"]:
        if not row["issues"]:
            continue
        try:
            results.append(repair_project(row["project_id"]))
        except Exception as exc:  # noqa: BLE001
            results.append({"project_id": row["project_id"], "ok": False,
                            "fixed": [{"code": "repair_failed", "level": "error",
                                       "detail": f"{type(exc).__name__}: {exc}"}]})
    after = scan()
    return {
        "ok": True,
        "before": before["summary"],
        "after": after["summary"],
        "repaired": [r for r in results if r.get("fixed")],
        "skipped": len(before["projects"]) - len(results),
    }
