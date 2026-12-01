"""技能包的安装、读取与开关。

落盘结构（原样保留，不改写用户的文件）：
    <项目>/skills/index.json      元信息与开关
    <项目>/skills/<slug>/SKILL.md 原文件
    <项目>/skills/<slug>/reference/... 原样

为什么不把技能放到全局：同一套「文风规范」用在两本书上未必合适，而且项目要能整体
拷走。技能是项目资产，不是应用配置。
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import threading
import time
import uuid
import zipfile
from pathlib import Path
from typing import Any

from ..paths import HOME_DIR
from ..project.store import PROJECTS_DIR, valid_pid
from . import frontmatter
from .frontmatter import SkillError
from .model import SkillManifest, SkillMeta
from .. import textio

_LOCK = threading.RLock()
MAX_FILES = 400
MAX_TOTAL = 32 * 1024 * 1024
MAX_FILE = 6 * 1024 * 1024
MAX_RATIO = 300
TEXT_SUFFIX = {".md", ".markdown", ".txt", ".json", ".yaml", ".yml", ".csv"}
_SKIP_DIR = {"__MACOSX", ".git", ".svn", "node_modules", "__pycache__"}


def root(pid: str) -> Path:
    if not valid_pid(pid or ""):
        raise ValueError(f"非法的项目 id: {pid}")
    return PROJECTS_DIR / pid / "skills"


def skill_dir(pid: str, slug: str) -> Path:
    if not re.match(r"^[a-z0-9][a-z0-9._-]{0,63}$", slug or ""):
        raise ValueError(f"非法的技能 id: {slug}")
    return root(pid) / slug


def _load(pid: str) -> SkillManifest:
    path = root(pid) / "index.json"
    if not path.exists():
        return SkillManifest()
    try:
        return SkillManifest.model_validate_json(textio.read_text(path))
    except Exception:  # noqa: BLE001
        return SkillManifest()


def _save(pid: str, manifest: SkillManifest) -> None:
    base = root(pid)
    base.mkdir(parents=True, exist_ok=True)
    path = base / "index.json"
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(manifest.model_dump_json(indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def list_skills(pid: str) -> list[SkillMeta]:
    return list(_load(pid).skills)


def get(pid: str, slug: str) -> SkillMeta | None:
    return next((s for s in list_skills(pid) if s.slug == slug), None)


# ---- 安装 ----

def _slugify(name: str, fallback: str = "") -> str:
    raw = (name or fallback or "skill").strip().lower()
    s = re.sub(r"[^a-z0-9._-]+", "-", raw).strip("-._")
    s = re.sub(r"-{2,}", "-", s)
    return (s[:56] or "skill")


def _find_root(base: Path, depth: int = 3) -> Path | None:
    """找到含 SKILL.md 的目录。

    用户给的包里常常多套一层（novel-writing-skill/novel-writing-skill/SKILL.md）。
    按层往下找第一层命中的目录，而不是死认根目录。
    """
    base = base.resolve()
    level = [base]
    for _ in range(depth + 1):
        nxt: list[Path] = []
        for d in level:
            if (d / "SKILL.md").is_file():
                return d
            try:
                children = [c for c in sorted(d.iterdir())
                            if c.is_dir() and c.name not in _SKIP_DIR
                            and not c.name.startswith(".")]
            except OSError:
                continue
            nxt.extend(children)
        level = nxt
        if not level:
            break
    return None


def _check_zip(z: zipfile.ZipFile) -> None:
    infos = [i for i in z.infolist() if not i.is_dir()]
    if len(infos) > MAX_FILES:
        raise SkillError(f"压缩包内文件过多（{len(infos)} > {MAX_FILES}）")
    total = sum(i.file_size for i in infos)
    packed = sum(i.compress_size for i in infos) or 1
    if total > MAX_TOTAL:
        raise SkillError(f"解压后超过 {MAX_TOTAL // 1024 // 1024} MB，拒绝安装")
    if total / packed > MAX_RATIO:
        raise SkillError("压缩比异常，疑似压缩炸弹，拒绝安装")
    for i in infos:
        if i.file_size > MAX_FILE:
            raise SkillError(f"单文件过大：{i.filename}")
        name = i.filename.replace("\\", "/")
        if name.startswith("/") or ".." in name.split("/"):
            raise SkillError(f"压缩包内路径越界：{i.filename}")


def _copy_tree(src: Path, dst: Path) -> tuple[int, int]:
    """原样复制技能目录，返回 (文件数, 文本总字节)。跳过软链与隐藏目录。"""
    count = 0
    size = 0
    dst.mkdir(parents=True, exist_ok=True)
    for item in sorted(src.rglob("*")):
        rel = item.relative_to(src)
        if any(part in _SKIP_DIR or part.startswith(".") for part in rel.parts):
            continue
        if item.is_symlink():
            continue
        target = dst / rel
        if item.is_dir():
            target.mkdir(parents=True, exist_ok=True)
            continue
        if not item.is_file():
            continue
        if item.stat().st_size > MAX_FILE:
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(item, target)
        count += 1
        if item.suffix.lower() in TEXT_SUFFIX:
            size += target.stat().st_size
        if count > MAX_FILES:
            raise SkillError(f"技能包文件过多（超过 {MAX_FILES} 个）")
    return count, size


def _digest(folder: Path) -> str:
    h = hashlib.sha1()
    for item in sorted(folder.rglob("*")):
        if item.is_file() and not item.is_symlink():
            h.update(item.relative_to(folder).as_posix().encode())
            try:
                h.update(item.read_bytes()[:200_000])
            except OSError:
                pass
    return h.hexdigest()[:16]


def _meta_from(pid: str, folder: Path, slug: str, source: str) -> SkillMeta:
    md = folder / "SKILL.md"
    if not md.is_file():
        raise SkillError("技能包里没有 SKILL.md")
    text = textio.read_text(md)
    fm, body = frontmatter.split_frontmatter(text)
    name = frontmatter.pick(fm, "name") or slug
    desc = frontmatter.pick(fm, "description", "desc")
    when = frontmatter.pick(fm, "whenToUse", "when_to_use", "when")
    warnings: list[str] = []
    if not desc:
        warnings.append("frontmatter 缺 description，模型无法判断何时该用它")
    if len(desc) > 1200:
        warnings.append("description 过长（>1200 字），会挤占常驻预算")
    if not body.strip():
        warnings.append("SKILL.md 没有正文，只有 frontmatter")
    files = sum(1 for f in folder.rglob("*") if f.is_file())
    return SkillMeta(
        slug=slug, name=name, description=desc, when_to_use=when,
        version=frontmatter.pick(fm, "version"), license=frontmatter.pick(fm, "license"),
        files=files, chars=len(body), installed_at=time.time(), updated_at=time.time(),
        source=source, hash=_digest(folder), warnings=warnings,
    )


def install(pid: str, path: str, *, auto_load: bool = False,
            builtin: bool = False) -> SkillMeta:
    """从目录 / .zip / 单个 SKILL.md 安装。同名技能会被替换，开关状态保留。"""
    src = Path(path).expanduser()
    if not src.exists():
        raise SkillError(f"路径不存在：{src}")

    tmp: Path | None = None
    try:
        if src.is_file() and src.suffix.lower() == ".zip":
            tmp = HOME_DIR / "cache" / "skills" / uuid.uuid4().hex
            tmp.mkdir(parents=True, exist_ok=True)
            try:
                with zipfile.ZipFile(src) as z:
                    _check_zip(z)
                    z.extractall(tmp)
            except zipfile.BadZipFile as exc:
                raise SkillError("zip 文件损坏") from exc
            base = _find_root(tmp)
        elif src.is_dir():
            base = _find_root(src)
        elif src.is_file() and src.name.lower() == "skill.md":
            tmp = HOME_DIR / "cache" / "skills" / uuid.uuid4().hex
            tmp.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, tmp / "SKILL.md")
            base = tmp
        else:
            raise SkillError("只支持：技能目录、.zip、或单个 SKILL.md")

        if base is None:
            raise SkillError("没找到 SKILL.md —— 技能包的根目录必须有一个 SKILL.md")

        fm, _ = frontmatter.split_frontmatter((base / "SKILL.md").read_text("utf-8", errors="replace"))
        slug = _slugify(frontmatter.pick(fm, "name") or base.name, base.name)

        with _LOCK:
            manifest = _load(pid)
            existing = next((s for s in manifest.skills if s.slug == slug), None)
            old_enabled = existing.enabled if existing else True
            old_auto = existing.auto_load if existing else auto_load
            if len(manifest.skills) >= 60 and existing is None:
                raise SkillError("单个项目最多 60 个技能包")

            target = skill_dir(pid, slug)
            if target.exists():
                shutil.rmtree(target, ignore_errors=True)
            _copy_tree(base, target)

            meta = _meta_from(pid, target, slug, source=str(src))
            meta.enabled = old_enabled
            meta.auto_load = old_auto
            meta.builtin = builtin or bool(meta.builtin)
            manifest.skills = [s for s in manifest.skills if s.slug != slug] + [meta]
            _save(pid, manifest)
            return meta
    finally:
        if tmp is not None:
            shutil.rmtree(tmp, ignore_errors=True)


def install_text(pid: str, content: str, *, auto_load: bool = False) -> SkillMeta:
    """从粘贴的 SKILL.md 文本新建技能。适合现场写一条自己的规矩。"""
    if not (content or "").strip():
        raise SkillError("内容为空")
    tmp = HOME_DIR / "cache" / "skills" / uuid.uuid4().hex
    try:
        tmp.mkdir(parents=True, exist_ok=True)
        (tmp / "SKILL.md").write_text(content, encoding="utf-8", newline="\n")
        return install(pid, str(tmp), auto_load=auto_load)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def set_flags(pid: str, slug: str, *, enabled: bool | None = None,
              auto_load: bool | None = None) -> SkillMeta:
    with _LOCK:
        manifest = _load(pid)
        meta = next((s for s in manifest.skills if s.slug == slug), None)
        if meta is None:
            raise KeyError(slug)
        if enabled is not None:
            meta.enabled = bool(enabled)
        if auto_load is not None:
            meta.auto_load = bool(auto_load)
        meta.updated_at = time.time()
        _save(pid, manifest)
        return meta


def reload(pid: str, slug: str) -> SkillMeta:
    """重新读 SKILL.md 的 frontmatter（用户手改了文件之后用）。"""
    folder = skill_dir(pid, slug)
    if not folder.is_dir():
        raise KeyError(slug)
    with _LOCK:
        manifest = _load(pid)
        meta = next((s for s in manifest.skills if s.slug == slug), None)
        if meta is None:
            raise KeyError(slug)
        fresh = _meta_from(pid, folder, slug, meta.source)
        fresh.enabled, fresh.auto_load = meta.enabled, meta.auto_load
        fresh.installed_at = meta.installed_at
        manifest.skills = [fresh if s.slug == slug else s for s in manifest.skills]
        _save(pid, manifest)
        return fresh


def delete(pid: str, slug: str) -> bool:
    with _LOCK:
        manifest = _load(pid)
        before = len(manifest.skills)
        manifest.skills = [s for s in manifest.skills if s.slug != slug]
        if len(manifest.skills) == before:
            return False
        _save(pid, manifest)
    shutil.rmtree(skill_dir(pid, slug), ignore_errors=True)
    return True


# ---- 读取 ----

def body(pid: str, slug: str) -> tuple[dict[str, str], str]:
    md = skill_dir(pid, slug) / "SKILL.md"
    if not md.is_file():
        return {}, ""
    return frontmatter.split_frontmatter(md.read_text("utf-8", errors="replace"))


def tree(pid: str, slug: str) -> list[dict[str, Any]]:
    folder = skill_dir(pid, slug)
    if not folder.is_dir():
        return []
    out: list[dict[str, Any]] = []
    for item in sorted(folder.rglob("*")):
        if not item.is_file() or item.is_symlink():
            continue
        rel = item.relative_to(folder)
        if any(p.startswith(".") for p in rel.parts):
            continue
        out.append({
            "path": rel.as_posix(),
            "bytes": item.stat().st_size,
            "text": item.suffix.lower() in TEXT_SUFFIX,
        })
        if len(out) >= 500:
            break
    return out


def read_file(pid: str, slug: str, rel: str, limit: int = 24000) -> str:
    folder = skill_dir(pid, slug).resolve()
    target = (folder / rel).resolve()
    if folder != target and folder not in target.parents:
        raise SkillError("路径越界")
    if not target.is_file():
        raise SkillError(f"文件不存在：{rel}")
    if target.suffix.lower() not in TEXT_SUFFIX:
        raise SkillError("只能读取文本文件")
    if target.stat().st_size > 2 * 1024 * 1024:
        raise SkillError("文件过大")
    text = target.read_text("utf-8", errors="replace")
    return text[:limit] + ("\n…（已截断）" if len(text) > limit else "")


def to_dict(pid: str, meta: SkillMeta) -> dict[str, Any]:
    return meta.model_dump()


def manifest_json(pid: str) -> str:
    return json.dumps(_load(pid).model_dump(), ensure_ascii=False)
