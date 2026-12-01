"""AI 写知识库：只能写自己的条目，只能写当前这本书。"""

from __future__ import annotations

import asyncio
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-kbwrite-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.agent import tools  # noqa: E402
from snevol.knowledge import store as kb  # noqa: E402
from snevol.project import store as ps  # noqa: E402


class KbWriteTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.p1 = ps.create("书一", "").id
        cls.p2 = ps.create("书二", "").id

    def setUp(self):
        # 每个用例从空知识库开始：unittest 按字母序跑，不能依赖前一个用例的残留
        for pid in (self.p1, self.p2):
            for d in kb.list_docs(pid):
                kb.delete_doc(pid, d.id)

    def _write(self, pid, **args):
        return asyncio.run(tools.execute(pid, "write_knowledge", args))

    def test_create_only_in_current_book(self):
        out = self._write(
            self.p1, title="北境·气候补遗",
            content="# 北境\n\n## 冬季\n\n墨河封冻期从十月到次年三月。",
            tags=["地理"],
        )
        self.assertIn("已写入知识库", out)
        docs = kb.list_docs(self.p1)
        self.assertTrue(any(d.title == "北境·气候补遗" and d.source == "agent" for d in docs))
        self.assertEqual(kb.list_docs(self.p2), [])

    def test_append_updates_same_doc(self):
        self._write(self.p1, title="北境·气候补遗",
                    content="# 北境\n\n## 冬季\n\n墨河封冻期从十月到次年三月。")
        self._write(self.p1, title="北境·气候补遗", content="补充：极夜二十天。", mode="append")
        docs = [d for d in kb.list_docs(self.p1) if d.title == "北境·气候补遗"]
        self.assertEqual(len(docs), 1)
        body = kb.read_text(self.p1, docs[0].id)
        self.assertIn("墨河封冻期", body)
        self.assertIn("极夜二十天", body)

    def test_refuses_user_doc(self):
        user = kb.create_text(self.p1, title="用户世界观", content="这是用户手写的。", source="paste")
        out = self._write(self.p1, title="用户世界观", content="AI 想改")
        self.assertIn("拒绝", out)
        self.assertEqual(kb.read_text(self.p1, user.id), "这是用户手写的。")

    def test_refuses_by_doc_id(self):
        user = kb.create_text(self.p1, title="用户第二篇", content="别动。", source="file")
        out = self._write(self.p1, doc_id=user.id, title="x", content="改掉")
        self.assertIn("拒绝", out)
        self.assertEqual(kb.read_text(self.p1, user.id), "别动。")

    def test_dedup_does_not_claim_user_doc(self):
        kb.create_text(self.p1, title="用户第三篇", content="完全一致的内容。", source="paste")
        out = self._write(self.p1, title="AI 副本", content="完全一致的内容。")
        self.assertIn("未新建", out)
        self.assertEqual(len([d for d in kb.list_docs(self.p1) if d.title == "AI 副本"]), 0)

    def test_empty_content(self):
        out = self._write(self.p1, title="空", content="   ")
        self.assertIn("content 为空", out)

    def test_tool_registered(self):
        names = [t["function"]["name"] for t in tools.TOOLS]
        self.assertIn("write_knowledge", names)
        self.assertEqual(tools.RISK["write_knowledge"], "write")


if __name__ == "__main__":
    unittest.main(verbosity=2)
