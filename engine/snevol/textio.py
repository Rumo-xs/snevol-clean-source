"""文本读写的唯一入口。

存在的理由只有一个：**Windows 上的中文文本不是「一种」编码。**

- 记事本「UTF-8」另存会带 BOM（`\\ufeff`）。`json.loads` 遇到 BOM 直接抛，
  用户手改一次书名，这本书就从列表里消失了 —— 而且不知道是自己改坏的。
- 从别处拷来的 txt / md 常常是 GBK（甚至 GB18030 的扩展字）。按 UTF-8 读会
  全程 U+FFFD，看起来像「文件损坏」，其实一个字节都没丢。
- 同步盘写一半、杀毒软件隔离失败，会留下 0 字节或半截文件。

所以：读文本一律走这里，不要直接 `Path.read_text()`。
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

# 中文环境里最可能的编码顺序。gb18030 是 gbk 的超集，先试它。
_FALLBACKS = ("utf-8-sig", "gb18030")
_REPLACEMENT = "\ufffd"


def decode_bytes(raw: bytes) -> tuple[str, str]:
    """字节 → (文本, 实际用的编码)。

    先按 UTF-8（含 BOM）严格解；失败再按 GB18030。都不行才带替换符硬解 ——
    宁可显示乱码也不能让一个字都读不出来。
    """
    if not raw:
        return "", "utf-8"
    for enc in _FALLBACKS:
        try:
            return raw.decode(enc), enc
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace"), "utf-8/replace"


def read_text(path: Path) -> str:
    """读文本文件，BOM 与 GBK 都能吃。文件不存在返回空串。"""
    try:
        raw = path.read_bytes()
    except OSError:
        return ""
    return decode_bytes(raw)[0]


def read_json(path: Path) -> Any:
    """读 JSON，BOM 容忍。坏 JSON / 空文件返回 None，不抛。"""
    text = read_text(path).strip()
    if not text:
        return None
    try:
        return json.loads(text)
    except (json.JSONDecodeError, ValueError):
        return None


def looks_binary(raw: bytes, sample: int = 4096) -> bool:
    """粗判二进制：前 4KB 里出现 NUL 就当二进制。

    用来挡住「用户把 .exe 改名成 .txt 拖进知识库」这种事 ——
    不挡的话后面分块会把整个可执行文件当正文塞进上下文。
    """
    return b"\x00" in raw[:sample]


def has_replacement(text: str) -> bool:
    """解码时是否出现过替换符（= 说明编码判断错了）。"""
    return _REPLACEMENT in text
