"""SKILL.md 的 frontmatter 解析。

不引 PyYAML：技能包的 frontmatter 只用得到「键: 值」和 `>` / `|` 块标量两种写法，
为它装一个 YAML 依赖不值得。这里实现需要的子集，遇到不认识的写法保留原文而不是报错
——技能包是用户从各处拿来的，宁可多显示一行，也不要因为一个字段装不进去。
"""

from __future__ import annotations

import re

_DELIM = re.compile(r"^---\s*$")
_KEY = re.compile(r"^([A-Za-z_][A-Za-z0-9_.-]*)\s*:\s*(.*)$")
_ITEM = re.compile(r"^\s*-\s+(.*)$")


class SkillError(Exception):
    """技能包不合法，消息直接给用户看。"""


def _strip_quotes(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        inner = value[1:-1]
        return inner.replace('\\"', '"').replace("\\n", "\n").replace("''", "'")
    return value


def split_frontmatter(text: str) -> tuple[dict[str, str], str]:
    """返回 (frontmatter, 正文)。没有 frontmatter 时返回 ({}, 全文)。"""
    text = (text or "").replace("\ufeff", "").replace("\r\n", "\n")
    lines = text.split("\n")
    start = 0
    while start < len(lines) and not lines[start].strip():
        start += 1
    if start >= len(lines) or not _DELIM.match(lines[start].strip()):
        return {}, text

    end = None
    for i in range(start + 1, min(len(lines), start + 400)):
        if _DELIM.match(lines[i].strip()):
            end = i
            break
    if end is None:
        return {}, text

    head = lines[start + 1:end]
    body = "\n".join(lines[end + 1:]).lstrip("\n")
    return _parse(head), body


def _parse(lines: list[str]) -> dict[str, str]:
    out: dict[str, str] = {}
    i = 0
    n = len(lines)
    while i < n:
        line = lines[i]
        if not line.strip() or line.lstrip().startswith("#"):
            i += 1
            continue
        m = _KEY.match(line.strip())
        if not m:
            i += 1
            continue
        key, raw = m.group(1), m.group(2).strip()
        i += 1

        # 块标量：> 折行、| 保留换行
        if raw in (">", "|", ">-", "|-", ">+", "|+") or raw.startswith((">", "|")):
            style = raw[0]
            buf: list[str] = []
            while i < n:
                ln = lines[i]
                if ln.strip() and not ln.startswith((" ", "\t")):
                    break
                buf.append(ln.strip())
                i += 1
            joined = (" " if style == ">" else "\n").join(x for x in buf if x)
            out[key] = joined.strip()
            continue

        # 列表：收集 "- item"
        if raw == "" and i < n and _ITEM.match(lines[i]):
            items: list[str] = []
            while i < n:
                im = _ITEM.match(lines[i])
                if not im:
                    break
                items.append(_strip_quotes(im.group(1)))
                i += 1
            out[key] = "；".join(items)
            continue

        # 普通标量，允许后续缩进行续写
        parts = [_strip_quotes(raw)] if raw else []
        while i < n and lines[i].startswith((" ", "\t")) and lines[i].strip():
            if _KEY.match(lines[i].strip()):
                break
            parts.append(lines[i].strip())
            i += 1
        if parts:
            out[key] = re.sub(r"\s+", " ", " ".join(parts)).strip()
    return out


def pick(meta: dict[str, str], *names: str) -> str:
    """取第一个非空字段。兼容 whenToUse / when_to_use 两种写法。"""
    for name in names:
        v = meta.get(name)
        if v:
            return v.strip()
    return ""


def summary(meta: dict[str, str]) -> str:
    desc = pick(meta, "description", "desc")
    when = pick(meta, "whenToUse", "when_to_use", "when")
    if when and when not in desc:
        return (desc + "\n适用：" + when).strip()
    return desc
