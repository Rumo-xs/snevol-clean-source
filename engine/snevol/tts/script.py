"""把正文拆成可配音的句子，并判断每句是谁说的。

与 Dart 侧 `engine_dart/lib/src/tts_script.dart` 同一套规则、同一套输出字段 ——
两个引擎必须能互相替换，切引擎时音频清单不能变。
"""

from __future__ import annotations

import hashlib
import re
from dataclasses import dataclass, field
from typing import Any, Iterable

NARRATOR = "旁白"
UNKNOWN = "未知"

_CHAPTER_TITLE = re.compile(r"^第[0-9一二三四五六七八九十百千零两]+[章节卷回部]")
_COLON = re.compile(r"^([^：:]{1,12})[：:]\s*(.+)$")
_PAREN = re.compile(r"^[（(](.+)[）)]$")
_QUOTE = re.compile(r"[「『“\"]([^「『”」』\"]{1,800})[」』”\"]")
_STOPS = "。！？!?…"
_CLAUSE = "，,；;、"
_SKIP = re.compile(r"^[\s\-—*=~·。，、；：！？…]+$")


@dataclass
class Segment:
    index: int
    kind: str  # narration / dialogue / inner
    speaker: str
    text: str
    start: int
    end: int

    @property
    def chars(self) -> int:
        return len(re.sub(r"\s+", "", self.text))

    @property
    def hash(self) -> str:
        return hashlib.sha1(self.text.encode("utf-8")).hexdigest()[:16]

    def to_dict(self) -> dict[str, Any]:
        return {
            "index": self.index,
            "kind": self.kind,
            "speaker": self.speaker,
            "text": self.text,
            "start": self.start,
            "end": self.end,
            "chars": self.chars,
            "hash": self.hash,
        }


def parse_speech(
    text: str,
    characters: Iterable[str] = (),
    max_chars: int = 120,
) -> list[Segment]:
    names = _clean_names(characters)
    out: list[Segment] = []
    cursor = 0
    last_speaker = ""
    first_line = True

    for line in text.split("\n"):
        line_start = cursor
        cursor += len(line) + 1
        stripped = line.strip()
        if not stripped:
            continue

        # 首行的「第X章 标题」不朗读
        if first_line:
            first_line = False
            if _CHAPTER_TITLE.match(stripped):
                continue

        if _SKIP.match(stripped):
            continue

        lead = len(line) - len(line.lstrip())

        m = _PAREN.match(stripped)
        if m:
            inner = m.group(1).strip()
            if inner:
                _emit(out, "inner", NARRATOR, inner,
                      line_start + lead + 1, line_start + lead + 1 + len(inner))
            continue

        m = _COLON.match(stripped)
        if m:
            who = m.group(1).strip()
            if _match_name(who, names):
                said = m.group(2).strip()
                if said:
                    last_speaker = who
                    _emit(out, "dialogue", who, _strip_quotes(said),
                          line_start + lead, line_start + lead + len(stripped))
                continue

        matches = list(_QUOTE.finditer(line))
        if not matches:
            _emit_narration(out, line, line_start, max_chars)
            continue

        pos = 0
        for mt in matches:
            if mt.start() > pos:
                _emit_narration(out, line[pos:mt.start()], line_start + pos, max_chars)
            said = mt.group(1).strip()
            if said:
                before = line[:mt.start()]
                after = line[mt.end():mt.end() + 24]
                who = (_find_speaker(before, names) or
                       _find_speaker(after, names, prefer_first=True) or
                       last_speaker or UNKNOWN)
                last_speaker = who
                _emit(out, "dialogue", who, said,
                      line_start + mt.start() + 1,
                      line_start + mt.start() + 1 + len(said))
            pos = mt.end()
        if pos < len(line):
            _emit_narration(out, line[pos:], line_start + pos, max_chars)

    return [
        Segment(index=i, kind=s.kind, speaker=s.speaker, text=s.text,
                start=s.start, end=s.end)
        for i, s in enumerate(out)
    ]


def _emit(out: list[Segment], kind: str, speaker: str, text: str, start: int, end: int) -> None:
    t = text.strip()
    if not t:
        return
    out.append(Segment(index=len(out), kind=kind, speaker=speaker, text=t,
                       start=start, end=end))


def _emit_narration(out: list[Segment], raw: str, base: int, max_chars: int) -> None:
    if not raw.strip():
        return
    if not re.search(r"[\u4e00-\u9fa5A-Za-z0-9]", raw):
        return
    left = len(raw) - len(raw.lstrip())
    for piece, s, e in _sentences(raw, base, max_chars):
        _emit(out, "narration", NARRATOR, piece, s, e)
    _ = left


def _sentences(text: str, base: int, max_chars: int) -> list[tuple[str, int, int]]:
    out: list[tuple[str, int, int]] = []
    start = 0
    i = 0
    n = len(text)

    def push(a: int, b: int) -> None:
        if b <= a:
            return
        raw = text[a:b]
        left = len(raw) - len(raw.lstrip())
        right = len(raw.rstrip())
        if right <= left:
            return
        out.append((raw[left:right].strip(), base + a + left, base + a + right))

    while i < n:
        ch = text[i]
        too_long = i - start >= max_chars
        if ch in _STOPS and not too_long:
            j = i + 1
            while j < n and (text[j] in _STOPS or text[j] in "」』”"):
                j += 1
            push(start, j)
            start = i = j
            continue
        if too_long:
            cut = -1
            for k in range(i, start, -1):
                if text[k] in _CLAUSE:
                    cut = k + 1
                    break
            end = cut if cut > start else i
            push(start, end)
            start = i = end
            continue
        i += 1
    push(start, n)
    return out


def _clean_names(raw: Iterable[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for n in raw:
        t = (n or "").strip()
        if not (2 <= len(t) <= 8):
            continue
        if t in seen:
            continue
        seen.add(t)
        out.append(t)
    out.sort(key=len, reverse=True)
    return out


def _find_speaker(around: str, names: list[str], prefer_first: bool = False) -> str | None:
    if not names:
        return None
    tail = around[:28] if prefer_first else around[-28:]
    best = None
    best_at = -1
    for name in names:
        i = tail.find(name) if prefer_first else tail.rfind(name)
        if i < 0:
            continue
        if best_at < 0 or (i < best_at if prefer_first else i > best_at):
            best_at = i
            best = name
    return best


def _match_name(who: str, names: list[str]) -> str | None:
    if who in names:
        return who
    head = re.split(r"[（(]", who)[0].strip()
    return head if head in names else None


def _strip_quotes(s: str) -> str:
    t = s.strip()
    for left, right in (("「", "」"), ("『", "』"), ("“", "”"), ('"', '"')):
        if len(t) >= 2 and t.startswith(left) and t.endswith(right):
            t = t[1:-1].strip()
    return t
