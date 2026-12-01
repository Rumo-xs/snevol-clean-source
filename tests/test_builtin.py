"""固有知识库：建书自带的分组、两篇常驻文档、十套默认停用的题材规范、任务日志。

这个文件只测「建项目时自动做了什么」与「任务结束时写了什么」，
不重复测技能包本身的装卸（那在 test_skills.py）。
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-builtin-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
os.environ["SNEVOL_MODS_DIR"] = str(ROOT / "mods")
sys.path.insert(0, str(ROOT / "engine"))


def setUpModule() -> None:
    # 模块级 env 会在「一次跑多个文件」时被别的模块覆盖，必须在跑本模块时再置一次
    os.environ.pop("SNEVOL_BUILTIN", None)
    os.environ.pop("SNEVOL_BUILTIN_MODS", None)


def tearDownModule() -> None:
    # 设了几个就 pop 几个：只弹 BUILTIN 会把 MODS 开关漏给下一个模块
    os.environ.pop("SNEVOL_BUILTIN", None)
    os.environ.pop("SNEVOL_BUILTIN_MODS", None)


from snevol.knowledge import store as kb  # noqa: E402
from snevol.project import builtin, store as ps  # noqa: E402
from snevol.skills import prompt as sk_prompt, store as sk  # noqa: E402


class BuiltinTest(unittest.TestCase):
    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(_HOME, ignore_errors=True)

    def setUp(self) -> None:
        self.pid = ps.create("固有库").id

    def test_group_and_docs_exist(self) -> None:
        self.assertIn(builtin.BUILTIN_GROUP, kb.group_list(self.pid))
        docs = {d.title: d for d in kb.list_docs(self.pid)}
        self.assertIn(builtin.MEMORY_TITLE, docs)
        self.assertIn(builtin.LOG_TITLE, docs)
        self.assertTrue(docs[builtin.MEMORY_TITLE].always, "必须记忆要每次注入")
        self.assertFalse(docs[builtin.LOG_TITLE].always, "任务日志不该常驻")
        for d in docs.values():
            self.assertEqual(d.group, builtin.BUILTIN_GROUP)
        # 常驻文档不能写太长：注入预算只有几百字，超了等于没写
        self.assertLess(docs[builtin.MEMORY_TITLE].chars, builtin.MEMORY_SOFT_MAX)

    def test_mods_installed_but_disabled(self) -> None:
        items = [s for s in sk.list_skills(self.pid) if s.builtin]
        # 数量跟着 mods/ 目录走，不写死：加一套模组不该让测试变红
        available = len([d for d in (ROOT / "mods").iterdir()
                         if (d / "SKILL.md").is_file()])
        self.assertEqual(len(items), available,
                         f"应预装 {available} 套，实际 {len(items)}")
        self.assertTrue(all(not s.enabled for s in items), "十套必须默认停用")
        self.assertTrue(all(not s.auto_load for s in items))

    def test_dormant_block_is_visible_but_thin(self) -> None:
        block = sk_prompt.index_block(self.pid)
        self.assertIn("内置题材规范", block)
        for slug in ("xuanhuan", "xiuzhen", "yanqing"):
            self.assertIn(slug, block)
        # 只是「有它」的目录，不展开正文
        self.assertLess(len(block), 1600)
        self.assertNotIn("\n## ", block)   # 只有目录，没有正文小节

    def test_log_appends_rows(self) -> None:
        before = self._log_text()
        ok = builtin.log_task(self.pid, kind="改章节", subject="把第 3 章改成第一人称",
                              summary="改完 3 章。", model="ds-v4.1",
                              in_tokens=12000, out_tokens=3000, elapsed_ms=61000,
                              chapter="ch003")
        self.assertTrue(ok)
        after = self._log_text()
        self.assertGreater(len(after), len(before))
        self.assertIn("ch003", after)
        self.assertIn("12kin/3kout", after)
        # 再记一条：只追加，不覆盖
        builtin.log_task(self.pid, kind="对话", summary="查了伏笔。")
        self.assertEqual(self._log_text().count("\n| "), after.count("\n| ") + 1)

    def test_ensure_is_idempotent(self) -> None:
        builtin.ensure(self.pid)
        builtin.ensure(self.pid)
        titles = [d.title for d in kb.list_docs(self.pid)]
        self.assertEqual(titles.count(builtin.MEMORY_TITLE), 1)
        self.assertEqual(titles.count(builtin.LOG_TITLE), 1)
        self.assertEqual(len([s for s in sk.list_skills(self.pid) if s.builtin]),
                         len([d for d in (ROOT / "mods").iterdir()
                              if (d / "SKILL.md").is_file()]))

    def test_memory_edits_are_kept(self) -> None:
        doc = builtin.memory_doc(self.pid)
        kb.update_doc(self.pid, doc.id, {"content": "# 必须记忆\n\n- 主角底线：不杀人\n"})
        builtin.ensure(self.pid)          # 修复不该覆盖用户改过的记忆
        self.assertIn("不杀人", kb.read_text(self.pid, doc.id))

    def test_repair_restores_deleted_pack(self) -> None:
        """删掉某套的分册后：只读检查要报出来，POST 修复要能补回来。"""
        target = self.pid
        refs = __import__("snevol.skills.store", fromlist=["x"]).skill_dir(target, "xuanhuan") / "references"
        shutil.rmtree(refs)
        self.assertIn("xuanhuan", builtin.stats(target)["broken"])
        builtin.ensure(target)                      # 普通 ensure 不重建（已装过）
        self.assertFalse(refs.exists(), "普通 ensure 不该碰完好的包之外的东西")
        builtin.ensure(target, force=True)           # 修复模式
        self.assertTrue((refs / "01_开局工程.md").is_file())
        self.assertEqual(builtin.stats(target)["broken"], [])

    def test_reserved_group_cannot_be_renamed_or_dissolved(self) -> None:
        with self.assertRaises(ValueError):
            kb.rename_group(self.pid, builtin.BUILTIN_GROUP, "别的名字")
        with self.assertRaises(ValueError):
            kb.dissolve_group(self.pid, builtin.BUILTIN_GROUP)

    def _log_text(self) -> str:
        doc = next(d for d in kb.list_docs(self.pid) if d.title == builtin.LOG_TITLE)
        return kb.read_text(self.pid, doc.id)


class KillSwitchTest(unittest.TestCase):
    def test_env_off_writes_nothing(self) -> None:
        os.environ["SNEVOL_BUILTIN"] = "0"
        try:
            pid = ps.create("干净书").id
        finally:
            os.environ.pop("SNEVOL_BUILTIN", None)
        self.assertEqual(kb.group_list(pid), [])
        self.assertEqual(sk.list_skills(pid), [])


if __name__ == "__main__":
    unittest.main()
