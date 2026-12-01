"""<NICKNAME>这个人的状态：谁在推进它、它怎么落盘、它怎么读回给模型。

这一层的存在意义是"人格归引擎管"：
以前情绪是客户端看界面反推的（回复超过 400 字就当满足），
现在由引擎按真实发生的事推进，再喂回给模型自己看。
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-char-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol import character  # noqa: E402


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class CharacterTest(unittest.TestCase):
    def setUp(self):
        character.reset_for_test()

    def test_开始一轮就是看稿状态(self):
        c = character.get()
        c.begin_run()
        self.assertEqual(c.mood, "reading")

    def test_写了文件才算干了活(self):
        c = character.get()
        c.begin_run()
        c.on_tool("read_chapter", "read")
        self.assertFalse(c.did_work)
        c.on_tool("update_character", "write")
        self.assertTrue(c.did_work)
        self.assertEqual(c.mood, "content")

    def test_收尾取最后一句_太长就不取(self):
        c = character.get()
        c.begin_run()
        c.on_final("改好了。声线锚点也加上了。")
        self.assertEqual(c.last_line, "声线锚点也加上了")

        c.begin_run()
        c.on_final("先说一句要紧的。这一段收尾特别长，长到根本塞不进气泡里，"
                   "所以宁可不取，也不要塞半句进去。")
        self.assertEqual(c.last_line, "声线锚点也加上了", "长句不该覆盖上一句好的")

    def test_反问时不装满足(self):
        c = character.get()
        c.begin_run()
        c.on_tool("write_chapter", "write")
        c.on_final("要我按这九条改一稿？")
        self.assertEqual(c.mood, "glance")

    def test_报错会慌_亲密度会掉(self):
        c = character.get()
        c.begin_run()
        before = c.affinity
        c.on_error()
        self.assertEqual(c.mood, "panic")
        self.assertEqual(c.affinity, max(0, before - 1))

    def test_自我认知里带上一句自己说的话(self):
        c = character.get()
        c.begin_run()
        c.on_tool("update_character", "write")   # 干了活 → 满足
        c.on_final("改好了。声线锚点也加上了。")
        brief = c.brief()
        self.assertIn("满足", brief)
        self.assertIn("声线锚点也加上了", brief)

    def test_落盘与重启后还记得(self):
        c = character.get()
        c.begin_run()
        c.on_tool("write_chapter", "write")
        c.on_final("改好了。这一章收干净了。")
        character.save()

        character.reset_for_test()
        again = character.get()
        self.assertEqual(again.mood, "content")
        self.assertEqual(again.last_line, "这一章收干净了")
        self.assertGreater(again.affinity, 40)


if __name__ == "__main__":
    unittest.main()
