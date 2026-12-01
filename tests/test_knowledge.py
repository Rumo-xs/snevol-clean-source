"""知识库的确定性测试：分块、抽取、检索、预算。

不依赖模型、不依赖网络，秒级可重复 —— 这一层坏了，写出来的每一章都会跟着漂。
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-kb-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.knowledge import chunker, extract, index as kb_index, inject  # noqa: E402
from snevol.knowledge import store as kb_store  # noqa: E402
from snevol.project import store as ps  # noqa: E402


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class ChunkTest(unittest.TestCase):
    def test_heading_creates_chunk_and_keeps_path(self):
        text = """# 北境

## 气候

冬季长达六个月，墨河结冰可行车马。

## 山门

玄天宗山门在断崖北侧，只有一条石阶，共九百级。
"""
        chunks = chunker.split("k001", "北境志", text)
        self.assertGreaterEqual(len(chunks), 2)
        headings = [c.heading for c in chunks]
        self.assertIn("北境 / 气候", headings)
        self.assertIn("北境 / 山门", headings)

    def test_short_sections_are_not_merged_across_headings(self):
        """短段合并只能发生在同一小节内，否则出处会张冠李戴。"""
        text = "## 掌门\n\n现任玄微。\n\n## 门规\n\n不得私斗。\n"
        chunks = chunker.split("k001", "宗门志", text)
        for c in chunks:
            if "门规" in c.text:
                self.assertIn("门规", c.heading)

    def test_long_paragraph_split_on_sentence(self):
        para = "他推开门。" * 400
        chunks = chunker.split("k001", "长文", para)
        self.assertGreater(len(chunks), 1)
        self.assertTrue(all(c.chars <= chunker.HARD_MAX + 40 for c in chunks))

    def test_empty_returns_empty(self):
        self.assertEqual(chunker.split("k001", "空", "   \n\n "), [])


class ExtractTest(unittest.TestCase):
    def test_gb18030_fallback(self):
        raw = "北境冬季长达六个月。".encode("gb18030")
        text, enc = extract.decode_text(raw)
        self.assertEqual(enc, "gb18030")
        self.assertIn("北境", text)

    def test_docx_paragraphs(self):
        tmp = Path(tempfile.mkdtemp())
        try:
            doc = tmp / "a.docx"
            xml = ("<w:document><w:body>"
                   "<w:p><w:r><w:t>玄天宗</w:t></w:r></w:p>"
                   "<w:p><w:r><w:t>九百级石阶</w:t></w:r></w:p>"
                   "</w:body></w:document>")
            with zipfile.ZipFile(doc, "w") as z:
                z.writestr("word/document.xml", xml)
            text, enc, ext = extract.extract(doc)
            self.assertEqual(ext, "docx")
            self.assertIn("玄天宗", text)
            self.assertIn("九百级石阶", text)
            self.assertIn("\n", text)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_epub_follows_spine_order(self):
        tmp = Path(tempfile.mkdtemp())
        try:
            book = tmp / "a.epub"
            container = ('<container><rootfiles><rootfile full-path="OEBPS/content.opf"/>'
                         '</rootfiles></container>')
            opf = ('<package><manifest>'
                   '<item id="c2" href="c2.xhtml"/><item id="c1" href="c1.xhtml"/>'
                   '</manifest><spine>'
                   '<itemref idref="c1"/><itemref idref="c2"/>'
                   '</spine></package>')
            with zipfile.ZipFile(book, "w") as z:
                z.writestr("META-INF/container.xml", container)
                z.writestr("OEBPS/content.opf", opf)
                z.writestr("OEBPS/c1.xhtml", "<html><body><p>第一章</p></body></html>")
                z.writestr("OEBPS/c2.xhtml", "<html><body><p>第二章</p></body></html>")
            text, _enc, _ext = extract.extract(book)
            self.assertLess(text.index("第一章"), text.index("第二章"))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_unsupported_extension_is_explicit(self):
        tmp = Path(tempfile.mkdtemp())
        try:
            bad = tmp / "a.pdf"
            bad.write_bytes(b"%PDF-1.4")
            with self.assertRaises(extract.ExtractError):
                extract.extract(bad)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class StoreAndSearchTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.project = ps.create("测试书", "记忆")
        cls.pid = cls.project.id

    def test_create_dedupe_and_update(self):
        body = "# 北境\n\n## 气候\n\n墨河冬季结冰，可行车马。\n"
        doc = kb_store.create_text(self.pid, title="北境志", content=body)
        again = kb_store.create_text(self.pid, title="北境志", content=body)
        self.assertEqual(doc.id, again.id)  # 同内容不制造副本
        updated = kb_store.update_doc(self.pid, doc.id, {"content": body + "\n补一句：极夜。"})
        self.assertGreater(updated.chars, doc.chars)

    def test_search_hits_right_section(self):
        kb_store.create_text(
            self.pid, title="宗门志",
            content="# 玄天宗\n\n## 掌门\n\n现任掌门道号玄微，性情寡言。\n\n"
                    "## 门规\n\n弟子不得私斗。\n")
        hits = kb_index.search(self.pid, "玄微 道号", top_k=4)
        self.assertTrue(hits)
        self.assertEqual(hits[0].title, "宗门志")
        self.assertIn("玄微", hits[0].text)

    def test_scope_filter_excludes_future_volume(self):
        project = ps.get(self.pid)
        kb_store.create_text(self.pid, title="第三卷设定", content="第三卷才出现的浮空城。",
                             scope="volume", scope_ref="3")
        ch = ps.add_chapter(self.pid, "第一章", 1)
        allowed = inject.allowed_ids(project, ps.get(self.pid).chapter(ch.id))
        doc = next(d for d in kb_store.list_docs(self.pid) if d.title == "第三卷设定")
        self.assertNotIn(doc.id, allowed)

    def test_inject_respects_budget(self):
        long_text = "# 长资料\n\n" + ("这句设定会重复很多次。" * 400)
        kb_store.create_text(self.pid, title="很长", content=long_text, always=True)
        project = ps.get(self.pid)
        text, meta = inject.build_block(project, instruction="写第一章",
                                        budget_tokens=300)
        self.assertLessEqual(inject._est(text), 320)
        self.assertIn("常驻设定", text)
        self.assertTrue(meta)

    def test_missing_doc_returns_empty_text(self):
        self.assertEqual(kb_store.read_text(self.pid, "k999"), "")
        self.assertIsNone(kb_store.get_doc(self.pid, "k999"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
