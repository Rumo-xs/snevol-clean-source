"""作者手写的约束：从私有知识库里取「禁写清单」这类文档。

为什么不让模型自动生成：禁写清单是作者的意图，不是从正文里能推断的东西。
模型写出来的"禁止项"只是对文风的观察，作者写的是"这一版不许出现什么"。
"""

from __future__ import annotations

from ..knowledge import store as kb

# 文档标题/标签命中这些词，就当作硬约束注入
_KEYS = ("禁写", "禁忌", "红线", "不许写", "不要写", "must not", "avoid")


def constraints(pid: str, limit: int = 1600) -> str:
    try:
        docs = kb.list_docs(pid)
    except Exception:  # noqa: BLE001
        return ""
    picked = []
    for d in docs:
        hay = f"{d.title} {' '.join(d.tags or [])}".lower()
        if any(k.lower() in hay for k in _KEYS):
            picked.append(d)
    if not picked:
        return ""
    per = max(280, limit // max(1, len(picked)))
    chunks = []
    for d in picked[:4]:
        try:
            text = kb.read_text(pid, d.id)
        except Exception:  # noqa: BLE001
            continue
        chunks.append(f"《{d.title}》\n{text[:per].strip()}")
    if not chunks:
        return ""
    return "【禁写清单（作者指定，必须遵守）】\n" + "\n\n".join(chunks)
