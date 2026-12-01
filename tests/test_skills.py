"""技能包的确定性测试：frontmatter、安装、越界、渐进披露预算。"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-skill-"))
os.environ["SNEVOL_HOME"] = str(_HOME)


def setUpModule() -> None:
    """这个文件测技能包装/卸/注入本身，不要让项目自带的十套规范掺和。

    用 setUpModule 而不是模块级赋值：`python -m unittest a b c` 会把几个模块
    一起 import，谁在 import 期写环境变量谁就赢了，跑单个模块和跑一批结果会不一样。
    """
    os.environ["SNEVOL_BUILTIN"] = "0"


def tearDownModule() -> None:
    os.environ.pop("SNEVOL_BUILTIN", None)


sys.path.insert(0, str(ROOT / "engine"))

from snevol.project import store as ps  # noqa: E402
from snevol.skills import frontmatter, prompt  # noqa: E402
from snevol.skills import store as sk  # noqa: E402
from snevol.skills.frontmatter import SkillError  # noqa: E402

SKILL_MD = """---
name: test-style
description: 测试用的写作规范，管句子长度。
whenToUse: >
  任何续写任务。
  也适用于改写。
version: "1.2"
---

# 规范

每段不超过三句。

见 reference/01-detail.md。
"""


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class FrontmatterTest(unittest.TestCase):
    def test_parse_basic_and_folded(self):
        fm, body = frontmatter.split_frontmatter(SKILL_MD)
        self.assertEqual(fm["name"], "test-style")
        self.assertEqual(fm["version"], "1.2")
        self.assertIn("任何续写任务", fm["whenToUse"])
        self.assertIn("也适用于改写", fm["whenToUse"])
        self.assertIn("# 规范", body)

    def test_no_frontmatter(self):
        fm, body = frontmatter.split_frontmatter("# 只有正文\n")
        self.assertEqual(fm, {})
        self.assertIn("只有正文", body)

    def test_quoted_and_list(self):
        fm, _ = frontmatter.split_frontmatter(
            '---\nname: "a-b"\ntags: ["x"]\n---\nbody')
        self.assertEqual(fm["name"], "a-b")


class InstallTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pid = ps.create("技能书", "").id
        cls.tmp = Path(tempfile.mkdtemp())

        # 故意多套一层目录：用户手上的包几乎都是这么打的
        root = cls.tmp / "outer" / "test-style"
        (root / "reference").mkdir(parents=True)
        (root / "SKILL.md").write_text(SKILL_MD, encoding="utf-8")
        (root / "reference" / "01-detail.md").write_text("# 细节\n句子要短。", encoding="utf-8")
        cls.zip_path = cls.tmp / "pack.zip"
        with zipfile.ZipFile(cls.zip_path, "w") as z:
            for f in root.rglob("*"):
                if f.is_file():
                    z.write(f, f.relative_to(cls.tmp))

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        # unittest 按字母序跑，不能指望「安装」那个用例先执行
        if sk.get(self.pid, "test-style") is None:
            sk.install(self.pid, str(self.zip_path))

    def test_install_zip_finds_nested_root(self):
        meta = sk.install(self.pid, str(self.zip_path))
        self.assertEqual(meta.slug, "test-style")
        self.assertEqual(meta.version, "1.2")
        self.assertEqual(meta.files, 2)
        self.assertTrue(meta.description.startswith("测试用的写作规范"))

    def test_tree_and_read_file(self):
        files = sk.tree(self.pid, "test-style")
        self.assertTrue(any(f["path"] == "reference/01-detail.md" for f in files))
        text = sk.read_file(self.pid, "test-style", "reference/01-detail.md")
        self.assertIn("句子要短", text)

    def test_path_traversal_blocked(self):
        for bad in ("../../project.json", "..\\..\\project.json", "/etc/passwd"):
            with self.assertRaises(SkillError):
                sk.read_file(self.pid, "test-style", bad)

    def test_flags_and_prompt(self):
        sk.set_flags(self.pid, "test-style", enabled=True, auto_load=True)
        meta = sk.get(self.pid, "test-style")
        self.assertTrue(meta.auto_load)
        idx = prompt.index_block(self.pid)
        self.assertIn("test-style", idx)
        body = prompt.bodies(self.pid, instruction="续写第三章", task="write")
        self.assertIn("每段不超过三句", body)
        self.assertIn("技能规范优先级", body)

    def test_disabled_skill_not_injected(self):
        sk.set_flags(self.pid, "test-style", enabled=False)
        self.assertEqual(prompt.index_block(self.pid), "")
        self.assertEqual(prompt.bodies(self.pid, instruction="续写", task="write"), "")
        sk.set_flags(self.pid, "test-style", enabled=True)

    def test_body_truncation(self):
        huge = "字" * 30000
        folder = sk.skill_dir(self.pid, "test-style")
        original = (folder / "SKILL.md").read_text(encoding="utf-8")
        try:
            (folder / "SKILL.md").write_text(original + "\n\n" + huge, encoding="utf-8")
            sk.reload(self.pid, "test-style")
            body = prompt.bodies(self.pid, instruction="续写", task="write")
            self.assertLessEqual(len(body), prompt.BODY_TOTAL + 800)
        finally:
            (folder / "SKILL.md").write_text(original, encoding="utf-8")
            sk.reload(self.pid, "test-style")

    def test_install_text(self):
        meta = sk.install_text(self.pid, """---
name: pasted-rule
description: 从剪贴板新建的规则
---
只写短句。""")
        self.assertEqual(meta.slug, "pasted-rule")

    def test_refuse_dir_without_skill_md(self):
        empty = self.tmp / "empty"
        empty.mkdir()
        with self.assertRaises(SkillError):
            sk.install(self.pid, str(empty))

    def test_delete(self):
        sk.install_text(self.pid, "---\nname: to-remove\ndescription: x\n---\nbody")
        self.assertTrue(sk.delete(self.pid, "to-remove"))
        self.assertIsNone(sk.get(self.pid, "to-remove"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
