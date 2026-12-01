"""分块。

为什么不能按固定字数硬切：设定文档的价值在标题层级里（「王朝更替」下的三条，
和「货币」下的三条，硬切到同一块就废了）。所以先按 Markdown 标题与空行切段，
再按预算装箱，跨块时带一段重叠。

目标 700 字/块：一段设定通常几百字，700 能保住完整语义，又不会一次吃掉太多预算。
"""

from __future__ import annotations

import re

from .model import Chunk

TARGET = 680
HARD_MAX = 1100
MIN_CHUNK = 24
OVERLAP = 180

_HEAD = re.compile(r"^(#{1,6})\s+(.+?)\s*#*\s*$")
_SENT = re.compile(r"(?<=[。！？；!?;])")
_CN_NUM = "一二三四五六七八九十百千零〇两"


def normalize(text: str) -> str:
    text = (text or "").replace("\ufeff", "").replace("\r\n", "\n").replace("\r", "\n")
    text = text.replace("\u3000", "  ").replace("\t", "  ")
    text = re.sub(r"[ ]{3,}", "  ", text)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def _split_long(para: str, limit: int) -> list[str]:
    """超长段落按句切。宁可断在句号，也不要断在半句话中间。"""
    if len(para) <= limit:
        return [para]
    out: list[str] = []
    buf = ""
    for piece in _SENT.split(para):
        if not piece:
            continue
        if len(buf) + len(piece) > limit and buf:
            out.append(buf)
            buf = piece
        else:
            buf += piece
    if buf:
        out.append(buf)
    return out


def _blocks(text: str) -> list[tuple[str, str]]:
    """切成 (标题路径, 段落) 列表。标题本身作为路径，不进正文。"""
    blocks: list[tuple[str, str]] = []
    stack: dict[int, str] = {}
    buf: list[str] = []

    def path() -> str:
        return " / ".join(stack[k] for k in sorted(stack))

    def flush() -> None:
        if not buf:
            return
        para = "\n".join(buf).strip()
        buf.clear()
        if para:
            blocks.append((path(), para))

    for raw in text.split("\n"):
        line = raw.rstrip()
        m = _HEAD.match(line.strip())
        if m:
            flush()
            level = len(m.group(1))
            stack = {k: v for k, v in stack.items() if k < level}
            stack[level] = m.group(2).strip()
            continue
        # 「第一章」「第 3 节」这类中文标题也当分隔，网文设定常用这种写法
        stripped = line.strip()
        if stripped and len(stripped) <= 40 and re.match(
            rf"^第[{_CN_NUM}\d]{{1,4}}[章节卷部篇]",
            stripped,
        ) and not stripped.endswith(("。", "，", "、")):
            flush()
            stack = {1: stripped}
            continue
        if not stripped:
            flush()
            continue
        buf.append(stripped)
    flush()
    return blocks


def split(doc_id: str, title: str, text: str) -> list[Chunk]:
    """把一篇文档切成检索块。切不动就返回单块，绝不丢内容。"""
    text = normalize(text)
    if not text:
        return []

    out: list[Chunk] = []
    cur: list[str] = []
    cur_heading = ""
    cur_len = 0

    def emit() -> None:
        nonlocal cur, cur_len, cur_heading
        body = "\n\n".join(cur).strip()
        if not body:
            cur, cur_len, cur_heading = [], 0, ""
            return
        # 只在小节内合并短段。跨小节合并会把「门规」挂到「掌门」名下，
        # 检索时给出的出处就是错的 —— 比不给出处更糟。
        if (out and len(body) < MIN_CHUNK
                and out[-1].heading == cur_heading):
            out[-1].text += "\n\n" + body
            cur, cur_len, cur_heading = [], 0, ""
            return
        out.append(Chunk(doc_id, title, len(out), cur_heading, body))
        cur, cur_len, cur_heading = [], 0, ""

    for heading, para in _blocks(text):
        # 换小节就换块：跨小节的块会让人分不清上下文
        if heading != cur_heading and cur:
            emit()
        cur_heading = heading
        for piece in _split_long(para, HARD_MAX):
            if cur_len + len(piece) + 2 > TARGET and cur:
                tail = cur[-1]
                emit()
                # 带一段重叠，避免答案正好压在切口上
                if len(tail) <= OVERLAP:
                    cur = [tail]
                    cur_heading = heading
                    cur_len = len(tail)
            cur.append(piece)
            cur_len += len(piece) + 2
            if cur_len >= HARD_MAX:
                emit()

    emit()
    return out or [Chunk(doc_id, title, 0, "", text[:HARD_MAX])]


def count_chars(text: str) -> int:
    return len(re.sub(r"\s", "", text or ""))


def preview(text: str, limit: int = 180) -> str:
    body = normalize(text).replace("\n", " ")
    return body[:limit] + ("…" if len(body) > limit else "")
