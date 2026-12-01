"""从各种文件里把「纯文本」捞出来。

支持的格式是按「小说作者手上真有的东西」选的：
    .txt / .md      —— 主要来源。中文 txt 十有八九是 GBK，必须先试 UTF-8 再回落 GB18030。
    .docx           —— Word 设定集。docx 就是 zip + XML，不必引 python-docx。
    .epub           —— 参考书 / 自己出过的电子书。按 OPF spine 顺序读，不能按文件名排序。
    .html           —— 网页存下来的资料。

不支持的格式要明确报错，不要返回一段乱码让用户以为成功了。
"""

from __future__ import annotations

import html
import re
import zipfile
from pathlib import Path

MAX_BYTES = 24 * 1024 * 1024
MAX_CHARS = 4_000_000
SUPPORTED = (".txt", ".md", ".markdown", ".docx", ".epub", ".html", ".htm")

_TAG = re.compile(r"<[^>]+>")
_SCRIPT = re.compile(r"<(script|style)\b[^>]*>.*?</\1>", re.S | re.I)
_BLOCK = re.compile(r"</(p|div|h[1-6]|li|tr|section|article|blockquote)>", re.I)
_BR = re.compile(r"<br\s*/?>", re.I)


class ExtractError(Exception):
    """抽取失败，消息直接给用户看。"""


def decode_text(data: bytes) -> tuple[str, str]:
    """返回 (文本, 编码)。中文 txt 的 GBK 回落是必须的，否则整本变问号。"""
    if data.startswith(b"\xef\xbb\xbf"):
        return data.decode("utf-8-sig", errors="replace"), "utf-8-sig"
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16", errors="replace"), "utf-16"
    try:
        return data.decode("utf-8"), "utf-8"
    except UnicodeDecodeError:
        pass
    try:
        return data.decode("gb18030"), "gb18030"
    except UnicodeDecodeError:
        return data.decode("utf-8", errors="replace"), "utf-8?"


def html_to_text(raw: str) -> str:
    raw = _SCRIPT.sub(" ", raw)
    raw = _BR.sub("\n", raw)
    raw = _BLOCK.sub("\n\n", raw)
    raw = _TAG.sub("", raw)
    raw = html.unescape(raw)
    raw = raw.replace("\xa0", " ")
    return re.sub(r"[ \t]+\n", "\n", re.sub(r"\n{3,}", "\n\n", raw)).strip()


def _docx_text(path: Path) -> str:
    try:
        with zipfile.ZipFile(path) as z:
            xml = z.read("word/document.xml").decode("utf-8", errors="replace")
    except KeyError as exc:
        raise ExtractError("这个 docx 里没有 word/document.xml，可能不是 Word 文档") from exc
    except zipfile.BadZipFile as exc:
        raise ExtractError("docx 文件损坏（zip 结构不完整）") from exc

    xml = re.sub(r"<w:tab[^>]*/>", "\t", xml)
    xml = re.sub(r"<w:br[^>]*/>", "\n", xml)
    # 段落结束 → 空行；表格单元格 → tab
    xml = re.sub(r"</w:p>", "\n", xml)
    xml = re.sub(r"</w:tc>", "\t", xml)
    xml = re.sub(r"</w:tr>", "\n", xml)
    text = html.unescape(_TAG.sub("", xml))
    text = text.replace("\u00a0", " ")
    return re.sub(r"\n{3,}", "\n\n", re.sub(r"[ \t]+\n", "\n", text)).strip()


def _opf_order(z: zipfile.ZipFile) -> list[str]:
    """按 spine 顺序列出正文文件。按文件名排序会把第 1 章排到第 10 章后面。"""
    try:
        container = z.read("META-INF/container.xml").decode("utf-8", errors="replace")
    except KeyError:
        return []
    m = re.search(r'full-path="([^"]+)"', container)
    if not m:
        return []
    opf_path = m.group(1)
    try:
        opf = z.read(opf_path).decode("utf-8", errors="replace")
    except KeyError:
        return []

    base = opf_path.rsplit("/", 1)[0] + "/" if "/" in opf_path else ""
    items = {i: h for i, h in re.findall(
        r'<item\b[^>]*\bid="([^"]+)"[^>]*\bhref="([^"]+)"', opf)}
    items.update({i: h for h, i in re.findall(
        r'<item\b[^>]*\bhref="([^"]+)"[^>]*\bid="([^"]+)"', opf)})
    spine = re.findall(r'<itemref\b[^>]*\bidref="([^"]+)"', opf)
    out: list[str] = []
    for ref in spine:
        href = items.get(ref)
        if href:
            out.append(base + href)
    return out


def _epub_text(path: Path) -> str:
    try:
        with zipfile.ZipFile(path) as z:
            names = _opf_order(z)
            if not names:
                names = sorted(n for n in z.namelist()
                               if n.lower().endswith((".xhtml", ".html", ".htm")))
            parts: list[str] = []
            for name in names:
                try:
                    raw = z.read(name).decode("utf-8", errors="replace")
                except KeyError:
                    continue
                body = html_to_text(raw)
                if body:
                    parts.append(body)
    except zipfile.BadZipFile as exc:
        raise ExtractError("epub 文件损坏（zip 结构不完整）") from exc
    if not parts:
        raise ExtractError("epub 里没有可读的正文文件")
    return "\n\n".join(parts)


def extract(path: str | Path) -> tuple[str, str, str]:
    """返回 (正文, 编码/说明, 扩展名)。失败抛 ExtractError。"""
    p = Path(path).expanduser()
    if not p.exists() or not p.is_file():
        raise ExtractError(f"文件不存在：{p}")
    if p.stat().st_size > MAX_BYTES:
        raise ExtractError(f"文件超过 {MAX_BYTES // 1024 // 1024} MB，请先拆分")
    suffix = p.suffix.lower()
    if suffix not in SUPPORTED:
        raise ExtractError(
            f"不支持 {suffix or '无扩展名'}；可先用 Word/Typora 另存为 .txt / .md / .docx"
        )

    if suffix == ".docx":
        text, enc = _docx_text(p), "docx"
    elif suffix == ".epub":
        text, enc = _epub_text(p), "epub"
    elif suffix in (".html", ".htm"):
        raw, enc = decode_text(p.read_bytes())
        text = html_to_text(raw)
    else:
        text, enc = decode_text(p.read_bytes())

    text = text.replace("\ufeff", "").strip()
    if not text:
        raise ExtractError("抽出来是空的：文件可能只有图片或扫描页")
    if len(text) > MAX_CHARS:
        text = text[:MAX_CHARS]
        enc += f"，已截断到 {MAX_CHARS} 字"
    return text, enc, suffix.lstrip(".")
