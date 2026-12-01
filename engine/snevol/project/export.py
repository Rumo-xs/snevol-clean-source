"""导出：纯文本（TXT）与 EPUB3。

为什么不再导 Markdown：那是给模型和编辑器看的中间格式，
读者/阅读器要的是 TXT 或 EPUB。EPUB 用标准库 zipfile 手写，不引依赖。
"""

from __future__ import annotations

import html
import time
import uuid
import zipfile
from pathlib import Path

from . import store


def _chapters(project, pid: str):
    for ch in project.ordered():
        try:
            body = store.read_chapter(pid, ch.id)
        except (KeyError, FileNotFoundError, OSError):
            body = ""
        yield ch, body


def _stamp() -> str:
    return time.strftime("%Y%m%d-%H%M")


def export_txt(project, pid: str) -> Path:
    out_dir = store.PROJECTS_DIR / pid / "exports"
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / f"{store.slugify(project.title)}-{_stamp()}.txt"

    parts: list[str] = [project.title, ""]
    if project.premise.strip():
        parts += [project.premise.strip(), ""]
    for ch, body in _chapters(project, pid):
        parts += [ch.display, ""]
        parts.append(body.rstrip() if body.strip() else "（本章暂无正文）")
        parts.append("")
        parts.append("")
    # utf-8-sig：Windows 记事本不开 BOM 会把中文认成 ANSI，直接乱码
    path.write_text("\n".join(parts).rstrip() + "\n", encoding="utf-8-sig")
    return path


_CSS = """body { font-family: serif; line-height: 1.85; margin: 1.2em; }
h1 { font-size: 1.4em; margin: 1.2em 0 1em; text-align: center; }
p { margin: 0 0 .75em; text-indent: 2em; }
p.noindent { text-indent: 0; }
"""


def _para_html(text: str) -> str:
    """把正文按行拆成段落。行首的全角空格交给 CSS 缩进，避免双份。"""
    out: list[str] = []
    for line in text.replace("\r\n", "\n").split("\n"):
        stripped = line.strip().lstrip("　")
        if not stripped:
            continue
        out.append(f"<p>{html.escape(stripped)}</p>")
    return "\n".join(out) or "<p class=\"noindent\">（本章暂无正文）</p>"


def _chapter_xhtml(title: str, body: str) -> str:
    return f"""<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head>
  <meta charset="utf-8"/>
  <title>{html.escape(title)}</title>
  <link rel="stylesheet" type="text/css" href="style.css"/>
</head>
<body>
  <h1>{html.escape(title)}</h1>
  {_para_html(body)}
</body>
</html>
"""


def export_epub(project, pid: str) -> Path:
    out_dir = store.PROJECTS_DIR / pid / "exports"
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / f"{store.slugify(project.title)}-{_stamp()}.epub"

    book_id = f"urn:uuid:{uuid.uuid4()}"
    modified = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    chapters = list(_chapters(project, pid))

    manifest: list[str] = []
    spine: list[str] = []
    nav_items: list[str] = []
    files: dict[str, str] = {}

    for i, (ch, body) in enumerate(chapters, start=1):
        name = f"chap{i:03d}.xhtml"
        files[f"OEBPS/{name}"] = _chapter_xhtml(ch.display, body)
        manifest.append(
            f'    <item id="c{i}" href="{name}" media-type="application/xhtml+xml"/>'
        )
        spine.append(f'    <itemref idref="c{i}"/>')
        nav_items.append(
            f'      <li><a href="{name}">{html.escape(ch.display)}</a></li>'
        )

    nav = f"""<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head><meta charset="utf-8"/><title>目录</title></head>
<body>
  <nav epub:type="toc" id="toc">
    <h1>目录</h1>
    <ol>
{chr(10).join(nav_items) if nav_items else '      <li><a href="chap001.xhtml">正文</a></li>'}
    </ol>
  </nav>
</body>
</html>
"""

    opf = f"""<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid" xml:lang="zh-CN">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="bookid">{book_id}</dc:identifier>
    <dc:title>{html.escape(project.title)}</dc:title>
    <dc:language>zh-CN</dc:language>
    <dc:creator><NICKNAME></dc:creator>
    <meta property="dcterms:modified">{modified}</meta>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="css" href="style.css" media-type="text/css"/>
{chr(10).join(manifest)}
  </manifest>
  <spine>
{chr(10).join(spine)}
  </spine>
</package>
"""

    container = """<?xml version="1.0" encoding="utf-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
"""

    with zipfile.ZipFile(path, "w") as zf:
        # mimetype 必须是第一个条目且不压缩，否则阅读器不认
        zf.writestr("mimetype", "application/epub+zip", zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml", container, zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.opf", opf, zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/nav.xhtml", nav, zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/style.css", _CSS, zipfile.ZIP_DEFLATED)
        for name, data in files.items():
            zf.writestr(name, data, zipfile.ZIP_DEFLATED)
    return path


def export_book(project, pid: str, fmt: str = "txt") -> Path:
    # 传进来的对象可能是加章之前的快照，重新读一次，别导出半本书
    fresh = store.get(pid)
    if fresh is not None:
        project = fresh
    fmt = (fmt or "txt").lower()
    if fmt == "epub":
        return export_epub(project, pid)
    return export_txt(project, pid)
