"""记忆检索：不是"最近"就完了，还要"相关"。

按时间倒序只解决连续性，解决不了「当前这场戏要用到三年前那条线索」。
这里加一层 BM25 检索：用当前场景做 query，在事实库和章节摘要里找相关条目。

不用向量模型 —— 中文按 bigram 切就够，零依赖、可测试、结果可复现。
"""

from __future__ import annotations

import math
import re
from collections import Counter
from dataclasses import dataclass

from .store import Project

_STOP = set("的了吗和与是在我他她它们这那有没就都很也再要不或者了着些一个")


def tokenize(text: str) -> list[str]:
    """中文按 bigram，英文按词。停用词去掉。"""
    text = (text or "").lower()
    tokens: list[str] = []
    # 中文片段按 bigram 切
    for seg in re.findall(r"[\u4e00-\u9fa5]+", text):
        if len(seg) == 1:
            if seg not in _STOP:
                tokens.append(seg)
            continue
        for i in range(len(seg) - 1):
            bg = seg[i:i + 2]
            if bg not in _STOP:
                tokens.append(bg)
    # 英文与数字按词
    tokens += [w for w in re.findall(r"[a-zA-Z0-9_]+", text) if len(w) > 1]
    return tokens


@dataclass
class Doc:
    key: str
    text: str
    tokens: list[str]
    kind: str        # fact / summary / state
    ref: object = None


def _bm25(qlen: int, tf: int, df: int, n_docs: int, avgdl: int,
          k1: float = 1.2, b: float = 0.75) -> float:
    if df == 0:
        return 0.0
    idf = math.log(1 + (n_docs - df + 0.5) / (df + 0.5))
    norm = tf * (k1 + 1) / (tf + k1 * (1 - b + b * qlen / max(avgdl, 1))
                            ) if qlen else 0.0
    return idf * norm


class MemoryIndex:
    """对一个项目建检索索引。事实、章节摘要、角色状态分开加权。"""

    def __init__(self, project: Project) -> None:
        self.project = project
        self.docs: list[Doc] = []
        self._build()

    def _build(self) -> None:
        for f in self.project.facts:
            self.docs.append(Doc(f"fact:{f.key}:{f.chapter}",
                                 f"{f.key} {f.value} {f.entity}",
                                 tokenize(f"{f.key} {f.value} {f.entity}"), "fact", f))
        for ch in self.project.chapters:
            text = f"{ch.display} {ch.summary} " + " ".join(ch.beats)
            self.docs.append(Doc(f"chapter:{ch.id}", text, tokenize(text), "summary", ch))
        for st in self.project.states:
            text = f"{st.character} {st.location} {st.condition} " + " ".join(st.knows)
            self.docs.append(Doc(f"state:{st.chapter}:{st.character}",
                                 text, tokenize(text), "state", st))

        self.df: Counter[str] = Counter()
        for d in self.docs:
            for t in set(d.tokens):
                self.df[t] += 1
        self.n = len(self.docs) or 1
        self.avgdl = (sum(len(d.tokens) for d in self.docs) / self.n) or 1.0

    def search(self, query: str, top_k: int = 6,
               kinds: tuple[str, ...] = ("fact", "summary", "state")) -> list[Doc]:
        q_tokens = tokenize(query)
        if not q_tokens:
            return []
        q_counter = Counter(q_tokens)

        scored: list[tuple[float, Doc]] = []
        for doc in self.docs:
            if doc.kind not in kinds:
                continue
            tf = Counter(doc.tokens)
            dl = len(doc.tokens)
            score = 0.0
            for term, qtf in q_counter.items():
                if tf.get(term):
                    score += _bm25(dl, tf[term], self.df.get(term, 0), self.n,
                                   self.avgdl) * (1 + 0.2 * (qtf - 1))
            if score > 0:
                # 事实命中应略高于摘要命中，避免整段摘要把精确细节挤下去
                weight = {"fact": 1.15, "summary": 1.0, "state": 1.05}[doc.kind]
                scored.append((score * weight, doc))

        scored.sort(key=lambda x: x[0], reverse=True)
        return [d for _, d in scored[:top_k]]


def related_block(project: Project, query: str, budget_tokens: int = 380) -> str:
    """按场景相关性取记忆。与按时间取的那一块互补，不重复。"""
    if not query.strip():
        return ""
    index = MemoryIndex(project)
    hits = index.search(query, top_k=10)
    lines: list[str] = []
    used = 0
    seen: set[str] = set()
    for d in hits:
        if d.kind == "fact":
            f = d.ref
            line = f"- {f.key}：{f.value}"
        elif d.kind == "summary":
            c = d.ref
            line = f"- {c.display}：{c.summary[:80]}"
        else:
            s = d.ref
            line = f"- {s.character}（{s.chapter}）：{s.location}{s.condition}"
        if line in seen:
            continue
        seen.add(line)
        cost = len(line) + 2
        if used + cost > budget_tokens:
            break
        lines.append(line)
        used += cost
    return "\n".join(lines)
