"""电子书导入：TXT / EPUB → 章节 + 原文只读层。

拆章不追求全自动：先给预览，用户确认后再落盘。
"""

from __future__ import annotations

import hashlib
import json
import re
import time
import zipfile
from html.parser import HTMLParser
from pathlib import Path
from typing import Any

from ..project import store

CH_RE = re.compile(
    r"^\s*(第[零一二三四五六七八九十百千万两0-9０-９]{1,8}[章回节卷][^\n]{0,40})$",
    re.M,
)
SKIP_TITLES = ("目录", "版权", "作者的话", "简介", "序言页")


def _sha(text: str) -> str:
    return hashlib.sha1(text.encode("utf-8", "replace")).hexdigest()


def _decode(raw: bytes) -> tuple[str, str]:
    for enc in ("utf-8-sig", "utf-8", "gb18030", "utf-16"):
        try:
            return raw.decode(enc), enc
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", "replace"), "utf-8?"


class _TextExtractor(HTMLParser):
    """把 xhtml 转成纯文本：段落/换行保留，标签丢掉。"""

    BLOCK = {"p", "div", "br", "h1", "h2", "h3", "h4", "li", "tr"}

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []
        self._skip = 0

    def handle_starttag(self, tag, attrs):  # noqa: D102
        if tag in ("script", "style"):
            self._skip += 1
        elif tag in self.BLOCK:
            self.parts.append("\n")

    def handle_endtag(self, tag):  # noqa: D102
        if tag in ("script", "style") and self._skip:
            self._skip -= 1
        elif tag in self.BLOCK:
            self.parts.append("\n")

    def handle_data(self, data):  # noqa: D102
        if not self._skip:
            self.parts.append(data)

    def text(self) -> str:
        raw = "".join(self.parts).replace("\r\n", "\n")
        lines = [re.sub(r"[ \t\u3000]+", " ", ln).strip() for ln in raw.split("\n")]
        return "\n".join(ln for ln in lines if ln)


def parse_txt(path: Path) -> dict[str, Any]:
    raw = path.read_bytes()
    text, enc = _decode(raw)
    matches = list(CH_RE.finditer(text))
    if not matches:
        raise ValueError("没有识别到章节标题（第X章 …）")

    chapters = []
    # 第一个标题之前的内容：够长才当序章
    head = text[: matches[0].start()].strip()
    if len(head) >= 200:
        chapters.append({"title": "序章", "body": head})

    for i, m in enumerate(matches):
        title = m.group(1).strip()
        start = m.end()
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        body = text[start:end].strip()
        if len(body) < 20:
            continue
        chapters.append({"title": title, "body": body})
    return {"encoding": enc, "chapters": chapters}


def parse_epub(path: Path) -> dict[str, Any]:
    with zipfile.ZipFile(path) as zf:
        container = zf.read("META-INF/container.xml").decode("utf-8", "replace")
        m = re.search(r'full-path="([^"]+)"', container)
        if not m:
            raise ValueError("EPUB 缺少 container.xml 里的 rootfile")
        opf_path = m.group(1)
        opf = zf.read(opf_path).decode("utf-8", "replace")
        base = opf_path.rsplit("/", 1)[0] + "/" if "/" in opf_path else ""

        id_href = dict(re.findall(r'<item[^>]*id="([^"]+)"[^>]*href="([^"]+)"', opf))
        id_href.update({k: v for v, k in re.findall(
            r'<item[^>]*href="([^"]+)"[^>]*id="([^"]+)"', opf)})
        spine = re.findall(r'<itemref[^>]*idref="([^"]+)"', opf)

        chapters = []
        for idref in spine:
            href = id_href.get(idref)
            if not href:
                continue
            try:
                data = zf.read(base + href)
            except KeyError:
                continue
            parser = _TextExtractor()
            parser.feed(data.decode("utf-8", "replace"))
            body = parser.text()
            if len(body) < 200:
                continue
            first = body.split("\n", 1)[0][:40]
            title = first if CH_RE.match(first) else first
            if title in SKIP_TITLES:
                continue
            chapters.append({"title": title, "body": body})
    return {"encoding": "utf-8", "chapters": chapters}


def preview(path_str: str) -> dict[str, Any]:
    path = Path(path_str)
    if not path.exists():
        raise ValueError(f"文件不存在：{path}")
    if path.suffix.lower() == ".epub":
        got = parse_epub(path)
    else:
        got = parse_txt(path)

    chapters = got["chapters"]
    if not chapters:
        raise ValueError("解析后没有正文")
    total = sum(len(c["body"]) for c in chapters)
    return {
        "ok": True,
        "file": path.name,
        "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        "format": path.suffix.lower().lstrip("."),
        "encoding": got["encoding"],
        "total_chars": total,
        "count": len(chapters),
        "chapters": [
            {
                "title": c["title"][:60],
                "first_line": c["body"].split("\n", 1)[0][:50],
                "chars": len(c["body"]),
            }
            for c in chapters
        ],
    }


def commit(path_str: str, title: str = "") -> dict[str, Any]:
    path = Path(path_str)
    if path.suffix.lower() == ".epub":
        got = parse_epub(path)
    else:
        got = parse_txt(path)

    book_title = (title or path.stem).strip()[:60]
    project = store.create(book_title, premise="")
    src_dir = store.PROJECTS_DIR / project.id / "source"
    src_dir.mkdir(parents=True, exist_ok=True)

    manifest = {
        "file": path.name,
        "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        "format": path.suffix.lower().lstrip("."),
        "encoding": got["encoding"],
        "imported_at": time.time(),
        "chapters": [],
    }

    for i, ch in enumerate(got["chapters"], start=1):
        try:
            created = store.add_chapter(project.id, ch["title"])
        except ValueError:
            # 同名章节（多卷本常见）：加后缀而不是丢弃
            created = store.add_chapter(project.id, f'{ch["title"]}（{i}）')
        store.write_chapter(project.id, created.id, ch["body"])
        (src_dir / f"{created.id}.txt").write_text(ch["body"], encoding="utf-8")
        manifest["chapters"].append(
            {"src": f"{created.id}.txt", "title": ch["title"],
             "project_chapter": created.id, "chars": len(ch["body"]),
             "hash": _sha(ch["body"])[:16]}
        )

    (src_dir / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    return {"ok": True, "project_id": project.id, "title": book_title,
            "chapters": len(manifest["chapters"])}
