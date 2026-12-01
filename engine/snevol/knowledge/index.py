"""知识库检索：纯 Python BM25，零依赖、可复现。

为什么不上向量：设定资料的关键是「专名精确命中」——「玄天宗」就该命中玄天宗，
而不是命中语义相近的「青云门」。中文 bigram + BM25 在专名上比 embedding 准，
还省掉一个几 GB 的运行时。真需要语义时，再在候选集里用模型重排也不迟。

索引按 index.json 的 mtime 缓存。任何增删改都会重写 manifest，缓存自动失效；
索引本身不落盘，删了能重建，符合「文件是真相源」。
"""

from __future__ import annotations

import math
from collections import Counter
from dataclasses import dataclass, field

from ..project.retrieval import tokenize
from . import store
from .chunker import split
from .model import Chunk, Hit, KDoc

_K1 = 1.3
_B = 0.72


@dataclass
class _Built:
    chunks: list[Chunk] = field(default_factory=list)
    toks: list[list[str]] = field(default_factory=list)
    df: Counter[str] = field(default_factory=Counter)
    avgdl: float = 1.0
    by_doc: dict[str, list[int]] = field(default_factory=dict)


_CACHE: dict[str, tuple[tuple, _Built]] = {}


def _key(pid: str, docs: list[KDoc]) -> tuple:
    try:
        mtime = (store.root(pid) / "index.json").stat().st_mtime
    except OSError:
        mtime = 0.0
    return (round(mtime, 3), len(docs), sum(d.chars for d in docs),
            sum(d.chunks for d in docs))


def _build(pid: str, docs: list[KDoc]) -> _Built:
    built = _Built()
    for doc in docs:
        body = store.read_text(pid, doc.id)
        if not body:
            continue
        for chunk in split(doc.id, doc.title, body):
            idx = len(built.chunks)
            built.chunks.append(chunk)
            built.toks.append(tokenize(f"{chunk.heading} {chunk.text}"))
            built.by_doc.setdefault(doc.id, []).append(idx)
    for toks in built.toks:
        for term in set(toks):
            built.df[term] += 1
    built.avgdl = (sum(len(t) for t in built.toks) / len(built.toks)) if built.toks else 1.0
    return built


def index(pid: str, docs: list[KDoc] | None = None) -> _Built:
    docs = docs if docs is not None else store.list_docs(pid)
    key = _key(pid, docs)
    cached = _CACHE.get(pid)
    if cached is not None and cached[0] == key:
        return cached[1]
    built = _build(pid, docs)
    _CACHE[pid] = (key, built)
    return built


def invalidate(pid: str) -> None:
    _CACHE.pop(pid, None)


def _bm25(tf: int, dl: int, df: int, n: int, avgdl: float) -> float:
    if df == 0 or tf == 0:
        return 0.0
    idf = math.log(1 + (n - df + 0.5) / (df + 0.5))
    denom = tf + _K1 * (1 - _B + _B * dl / max(avgdl, 1.0))
    return idf * tf * (_K1 + 1) / max(denom, 1e-6)


def search(
    pid: str,
    query: str,
    *,
    allowed: set[str] | None = None,
    top_k: int = 6,
    per_doc: int = 3,
    include_disabled: bool = False,
) -> list[Hit]:
    """在知识库里检索。allowed 是作用域过滤后的文档 id 集合。"""
    q = tokenize(query or "")
    if not q:
        return []
    docs = [d for d in store.list_docs(pid) if include_disabled or d.enabled]
    if allowed is not None:
        docs = [d for d in docs if d.id in allowed]
    if not docs:
        return []

    built = index(pid, docs)
    if not built.chunks:
        return []
    doc_map = {d.id: d for d in docs}
    q_counter = Counter(q)
    q_terms = set(q_counter)
    n = len(built.chunks)

    scored: list[tuple[float, int]] = []
    for i, toks in enumerate(built.toks):
        tf = Counter(toks)
        dl = len(toks)
        chunk = built.chunks[i]
        doc = doc_map.get(chunk.doc_id)
        if doc is None:
            continue
        score = 0.0
        for term in q_terms:
            hit = tf.get(term, 0)
            if not hit:
                continue
            score += _bm25(hit, dl, built.df.get(term, 0), n, built.avgdl)
        if score <= 0:
            continue
        # 标题命中是强信号：「人物小传」里一篇叫「林知夏」的资料，正文未必反复写名字
        head = set(tokenize(doc.title)) | set(tokenize(chunk.heading))
        overlap = len(q_terms & head)
        if overlap:
            score *= 1 + 0.22 * min(overlap, 4)
        if doc.always:
            score *= 1.08
        scored.append((score, i))

    scored.sort(key=lambda x: x[0], reverse=True)
    out: list[Hit] = []
    used: Counter[str] = Counter()
    for score, i in scored:
        chunk = built.chunks[i]
        if used[chunk.doc_id] >= per_doc:
            continue
        doc = doc_map[chunk.doc_id]
        used[chunk.doc_id] += 1
        out.append(Hit(
            doc_id=chunk.doc_id, title=doc.title, heading=chunk.heading,
            idx=chunk.idx, text=chunk.text, score=score,
            always=doc.always, scope=doc.scope, tags=list(doc.tags),
            source=doc.source,
        ))
        if len(out) >= top_k:
            break
    return out


def chunks_of(pid: str, kid: str, limit: int = 200) -> list[Chunk]:
    doc = store.get_doc(pid, kid)
    if doc is None:
        return []
    body = store.read_text(pid, kid)
    return split(kid, doc.title, body)[:limit]
