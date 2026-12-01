"""段落定位：段落 ID = 序号 + 内容指纹。

只靠序号不行（删一段就全错位），只靠哈希也不行（重复段落会撞）。
两者拼起来，改写才敢"只改这一段"。
"""

from __future__ import annotations

import hashlib

_PUNCT = "。！？…!?."


def split_spans(text: str) -> list[dict]:
    """按行切段。网文一行一段，空行丢掉。"""
    out: list[dict] = []
    lines = [ln.rstrip() for ln in text.replace("\r\n", "\n").split("\n")]
    idx = 0
    for line in lines:
        if not line.strip():
            continue
        idx += 1
        digest = hashlib.sha1(line.strip().encode("utf-8", "replace")).hexdigest()[:8]
        out.append({"id": f"p{idx:03d}-{digest}", "index": idx, "text": line})
    return out


def rejoin(spans: list[dict]) -> str:
    return "\n".join(s["text"] for s in spans)


def find(spans: list[dict], span_id: str) -> dict | None:
    return next((s for s in spans if s["id"] == span_id), None)


def tail_outside_quotes(text: str, limit: int = 800) -> str:
    """取结尾一段做前情，尽量从整句处开始。"""
    if len(text) <= limit:
        return text
    cut = text[-limit:]
    for i, ch in enumerate(cut):
        if ch in _PUNCT and i > 0:
            return cut[i + 1:].lstrip()
    return cut
