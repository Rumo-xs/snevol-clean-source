"""知识库落盘。

文件是真相源，索引可重建：
    <项目>/knowledge/index.json          元信息（标题、作用域、开关、字数）
    <项目>/knowledge/text/k001.md        抽取后的纯文本（检索与预览都读它）
    <项目>/knowledge/originals/k001.txt  原始文件副本（仅导入来源，便于回溯）

原文件也留一份，是因为用户半年后会发现「当初那份设定到底哪来的」比正文还重要。
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import threading
import time
from pathlib import Path
from typing import Any

from ..project.store import PROJECTS_DIR, valid_pid
from . import chunker, extract
from .model import KINDS, SCOPES, KDoc, KManifest, valid_id
from .. import textio

_LOCK = threading.RLock()
MAX_ORIGINAL_BYTES = 16 * 1024 * 1024
MAX_DOCS = 400

#: 建项目时自带的保留分组。允许改名会让"必须记忆"失去归属，直接禁掉。
BUILTIN_GROUP = "固有知识库"


def root(pid: str) -> Path:
    # pid 已由 project.store 校验过；这里再挡一次，避免任何调用方绕过
    if not valid_pid(pid or ""):
        raise ValueError(f"非法的项目 id: {pid}")
    return PROJECTS_DIR / pid / "knowledge"


def _paths(pid: str) -> tuple[Path, Path, Path]:
    base = root(pid)
    return base / "index.json", base / "text", base / "originals"


def _ensure(pid: str) -> None:
    _, text_dir, orig_dir = _paths(pid)
    text_dir.mkdir(parents=True, exist_ok=True)
    orig_dir.mkdir(parents=True, exist_ok=True)


def _load(pid: str) -> KManifest:
    path, _, _ = _paths(pid)
    if not path.exists():
        return KManifest()
    try:
        return KManifest.model_validate_json(textio.read_text(path))
    except Exception:  # noqa: BLE001 - 索引坏了不能拖垮写作，重建即可
        return KManifest()


def _save(pid: str, manifest: KManifest) -> None:
    _ensure(pid)
    path, _, _ = _paths(pid)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(manifest.model_dump_json(indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def _next_id(manifest: KManifest) -> str:
    used = {d.id for d in manifest.docs}
    i = 1
    while f"k{i:03d}" in used:
        i += 1
    return f"k{i:03d}"


def text_path(pid: str, kid: str) -> Path:
    if not valid_id(kid):
        raise ValueError(f"非法的文档 id: {kid}")
    _, text_dir, _ = _paths(pid)
    return text_dir / f"{kid}.md"


def list_docs(pid: str) -> list[KDoc]:
    with _LOCK:
        return list(_load(pid).docs)


def get_doc(pid: str, kid: str) -> KDoc | None:
    return next((d for d in list_docs(pid) if d.id == kid), None)


def read_text(pid: str, kid: str) -> str:
    path = text_path(pid, kid)
    if not path.exists():
        return ""
    return textio.read_text(path)


def _title_of(title: str, text: str, fallback: str) -> str:
    clean = (title or "").strip()
    if clean:
        return clean[:120]
    for line in text.split("\n")[:8]:
        line = line.strip().lstrip("#").strip()
        if 2 <= len(line) <= 60:
            return line
    return fallback


def _write_text(pid: str, kid: str, text: str) -> None:
    path = text_path(pid, kid)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")


def create_text(
    pid: str,
    *,
    title: str = "",
    content: str = "",
    kind: str = "doc",
    scope: str = "global",
    scope_ref: str = "",
    group: str = "",
    tags: list[str] | None = None,
    always: bool = False,
    source: str = "paste",
    origin: str = "",
    note: str = "",
) -> KDoc:
    """从纯文本新建一篇资料。同一内容重复导入时返回已有条目，不制造副本。"""
    body = chunker.normalize(content)
    if not body:
        raise ValueError("内容为空")
    digest = hashlib.sha1(body.encode("utf-8")).hexdigest()[:16]

    with _LOCK:
        manifest = _load(pid)
        for d in manifest.docs:
            if d.hash == digest and d.chars == chunker.count_chars(body):
                return d
        if len(manifest.docs) >= MAX_DOCS:
            raise ValueError(f"单个项目最多 {MAX_DOCS} 篇资料，请先删掉旧资料")

        kid = _next_id(manifest)
        chunks = chunker.split(kid, title, body)
        doc = KDoc(
            id=kid,
            title=_title_of(title, body, f"资料 {kid}"),
            kind=kind if kind in KINDS else "doc",
            scope=scope if scope in SCOPES else "global",
            scope_ref=scope_ref.strip(),
            group=group.strip()[:80],
            tags=[t.strip() for t in (tags or []) if t.strip()][:12],
            source=source,
            origin=origin,
            always=bool(always),
            chars=chunker.count_chars(body),
            chunks=len(chunks),
            created=time.time(),
            updated=time.time(),
            hash=digest,
            note=note.strip()[:500],
        )
        _write_text(pid, kid, body)
        manifest.docs.append(doc)
        if doc.group and doc.group not in manifest.groups:
            manifest.groups.append(doc.group)
        _save(pid, manifest)
        return doc


def import_file(pid: str, path: str, **kwargs: Any) -> KDoc:
    """导入一个磁盘文件。抽取失败抛 ExtractError，消息可直接展示。"""
    src = Path(path).expanduser().resolve()
    text, enc, ext = extract.extract(src)
    doc = create_text(pid, title=kwargs.pop("title", "") or src.stem,
                      content=text, source="file", origin=str(src), **kwargs)
    doc.note = (doc.note + f"｜来源 {enc}").strip("｜")
    with _LOCK:
        manifest = _load(pid)
        for i, d in enumerate(manifest.docs):
            if d.id == doc.id:
                manifest.docs[i] = doc
        _save(pid, manifest)
    # 留原始文件副本（大文件不留，避免知识库膨胀）
    try:
        if src.stat().st_size <= MAX_ORIGINAL_BYTES:
            _, _, orig_dir = _paths(pid)
            orig_dir.mkdir(parents=True, exist_ok=True)
            (orig_dir / f"{doc.id}{src.suffix.lower()}").write_bytes(src.read_bytes())
    except OSError:
        pass
    return doc


def update_doc(pid: str, kid: str, patch: dict[str, Any]) -> KDoc:
    with _LOCK:
        manifest = _load(pid)
        doc = next((d for d in manifest.docs if d.id == kid), None)
        if doc is None:
            raise KeyError(kid)

        content = patch.pop("content", None)
        if content is not None:
            body = chunker.normalize(str(content))
            if not body:
                raise ValueError("内容不能为空")
            _write_text(pid, kid, body)
            doc.chars = chunker.count_chars(body)
            doc.chunks = len(chunker.split(kid, doc.title, body))
            doc.hash = hashlib.sha1(body.encode("utf-8")).hexdigest()[:16]

        for key in ("title", "kind", "scope", "scope_ref", "group", "note"):
            if key in patch and patch[key] is not None:
                setattr(doc, key, str(patch[key]).strip()[:500])
        if doc.group and doc.group not in manifest.groups:
            manifest.groups.append(doc.group)
        if "tags" in patch and patch["tags"] is not None:
            doc.tags = [str(t).strip() for t in patch["tags"] if str(t).strip()][:12]
        for key in ("enabled", "always"):
            if key in patch and patch[key] is not None:
                setattr(doc, key, bool(patch[key]))
        if not doc.title:
            doc.title = f"资料 {kid}"
        doc.touch()
        _save(pid, manifest)
        return doc


def delete_doc(pid: str, kid: str) -> bool:
    with _LOCK:
        manifest = _load(pid)
        before = len(manifest.docs)
        manifest.docs = [d for d in manifest.docs if d.id != kid]
        if len(manifest.docs) == before:
            return False
        _save(pid, manifest)
    for path in (text_path(pid, kid), *(_paths(pid)[2].glob(f"{kid}.*"))):
        try:
            Path(path).unlink()
        except OSError:
            pass
    return True


def group_list(pid: str) -> list[str]:
    """分组名单（含空组），按建立顺序。"""
    with _LOCK:
        return list(_load(pid).groups)


def create_group(pid: str, name: str) -> list[str]:
    """建组（幂等）。返回完整名单。"""
    clean = (name or "").strip()[:80]
    with _LOCK:
        manifest = _load(pid)
        if clean and clean not in manifest.groups:
            manifest.groups.append(clean)
            _save(pid, manifest)
        return list(manifest.groups)


def rename_group(pid: str, old: str, new: str) -> int:
    """改组名：组内文档一起改。返回受影响的篇数。"""
    src, dst = (old or "").strip(), (new or "").strip()[:80]
    if not src or src == dst:
        return 0
    if src == BUILTIN_GROUP:
        raise ValueError(f"「{BUILTIN_GROUP}」是保留分组，不能改名")
    with _LOCK:
        manifest = _load(pid)
        n = 0
        for d in manifest.docs:
            if d.group == src:
                d.group = dst
                n += 1
        manifest.groups = [g for g in manifest.groups if g != src]
        if dst and dst not in manifest.groups:
            manifest.groups.append(dst)
        _save(pid, manifest)
        return n


def dissolve_group(pid: str, name: str) -> int:
    """解散：组内资料退回未分组，名单里去掉。返回退回的篇数。"""
    src = (name or "").strip()
    if not src:
        return 0
    if src == BUILTIN_GROUP:
        raise ValueError(f"「{BUILTIN_GROUP}」是保留分组，不能解散")
    with _LOCK:
        manifest = _load(pid)
        n = 0
        for d in manifest.docs:
            if d.group == src:
                d.group = ""
                n += 1
        manifest.groups = [g for g in manifest.groups if g != src]
        _save(pid, manifest)
        return n


def assign_group(pid: str, ids: list[str], group: str) -> int:
    """批量指派。group 传空串 = 退回未分组。返回真正改动的篇数。"""
    want = {i.strip() for i in ids if i and i.strip()}
    if not want:
        return 0
    dst = (group or "").strip()[:80]
    with _LOCK:
        manifest = _load(pid)
        n = 0
        for d in manifest.docs:
            if d.id in want and d.group != dst:
                d.group = dst
                n += 1
        if dst and dst not in manifest.groups:
            manifest.groups.append(dst)
        _save(pid, manifest)
        return n


def rebuild(pid: str) -> dict[str, Any]:
    """按当前正文重算字数/块数/指纹。改了分块策略或手改了 text 文件后跑一次。"""
    with _LOCK:
        manifest = _load(pid)
        for doc in manifest.docs:
            body = read_text(pid, doc.id)
            if not body:
                continue
            doc.chars = chunker.count_chars(body)
            doc.chunks = len(chunker.split(doc.id, doc.title, body))
            doc.hash = hashlib.sha1(body.encode("utf-8")).hexdigest()[:16]
        _save(pid, manifest)
    return stats(pid)


def stats(pid: str) -> dict[str, Any]:
    docs = list_docs(pid)
    return {
        "docs": len(docs),
        "enabled": sum(1 for d in docs if d.enabled),
        "always": sum(1 for d in docs if d.always),
        "chars": sum(d.chars for d in docs),
        "chunks": sum(d.chunks for d in docs),
    }


def to_dict(pid: str, doc: KDoc) -> dict[str, Any]:
    from .model import scope_label

    return {
        **doc.model_dump(),
        "scope_label": scope_label(doc),
        "preview": chunker.preview(read_text(pid, doc.id)),
    }
