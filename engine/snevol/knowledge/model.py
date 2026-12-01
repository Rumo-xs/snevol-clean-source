"""知识库的数据形状。

一篇文档 = 一份用户资料。它可以整本作用于全书，也可以只对本卷 / 本章 / 某角色生效。
作用域不是装饰：写第一卷时把第三卷的设定喂进去，等于提前剧透给自己。
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass, field

from pydantic import BaseModel, Field

SCOPES = ("global", "volume", "chapter", "character")
KINDS = ("doc", "note", "outline", "research", "qa")

_ID = re.compile(r"^k\d{3,}$")


def valid_id(kid: str) -> bool:
    return bool(_ID.match(kid or ""))


class KDoc(BaseModel):
    """一篇知识库文档的元信息。正文单独存在 text/<id>.md。"""

    id: str
    title: str = ""
    kind: str = "doc"                  # doc 资料 / note 笔记 / outline 大纲 / research 调研 / qa 问答
    scope: str = "global"              # global / volume / chapter / character
    scope_ref: str = ""                # 卷号 / 章节 id / 角色 id
    group: str = ""                    # 界面上的可折叠分组名；空串 = 未分组
    tags: list[str] = Field(default_factory=list)
    source: str = "paste"              # paste / file / chapter
    origin: str = ""                   # 原始文件路径，仅 file 来源
    enabled: bool = True
    always: bool = False               # 每次写作都注入（适合 500 字以内的硬设定）
    chars: int = 0
    chunks: int = 0
    created: float = 0.0
    updated: float = 0.0
    hash: str = ""
    note: str = ""

    def touch(self) -> None:
        self.updated = time.time()


class KManifest(BaseModel):
    version: int = 1
    docs: list[KDoc] = Field(default_factory=list)
    # 分组名单。空组没有任何文档承载，只能挂在 manifest 上。
    # 与 Dart 侧共写同一个 index.json，字段名必须一致。
    groups: list[str] = Field(default_factory=list)


@dataclass
class Chunk:
    """检索的最小单位。heading 是它所在的小节路径，用于给模型标注出处。"""

    doc_id: str
    title: str
    idx: int
    heading: str
    text: str

    @property
    def chars(self) -> int:
        return len(self.text)


@dataclass
class Hit:
    doc_id: str
    title: str
    heading: str
    idx: int
    text: str
    score: float = 0.0
    always: bool = False
    scope: str = "global"
    tags: list[str] = field(default_factory=list)
    source: str = "paste"

    @property
    def label(self) -> str:
        name = self.title + ("（AI 整理）" if self.source == "agent" else "")
        return f"《{name}》" + (f"·{self.heading}" if self.heading else "")

    def to_dict(self) -> dict:
        return {
            "doc_id": self.doc_id,
            "title": self.title,
            "heading": self.heading,
            "idx": self.idx,
            "score": round(self.score, 3),
            "always": self.always,
            "scope": self.scope,
            "tags": self.tags,
            "source": self.source,
            "chars": len(self.text),
            "snippet": self.text[:400],
        }


def scope_label(doc: KDoc) -> str:
    if doc.scope == "volume":
        return f"第{doc.scope_ref}卷"
    if doc.scope == "chapter":
        return f"仅 {doc.scope_ref}"
    if doc.scope == "character":
        return f"角色 {doc.scope_ref}"
    return "全书"
