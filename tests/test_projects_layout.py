"""书库布局：一本书一个可读目录（project/<书名>），以及按书的用量隔离。"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-layout-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.project import store  # noqa: E402
from snevol.store import db  # noqa: E402


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class NamingTest(unittest.TestCase):
    def test_chinese_title_kept(self):
        self.assertEqual(store.slugify("门后"), "门后")

    def test_illegal_chars_removed(self):
        self.assertEqual(store.slugify('门后: 第一部/上'), "门后 第一部上")

    def test_empty_title(self):
        self.assertEqual(store.slugify("   "), "未命名")

    def test_valid_pid(self):
        self.assertTrue(store.valid_pid("门后"))
        self.assertTrue(store.valid_pid("My Novel 2"))
        self.assertFalse(store.valid_pid("../etc"))
        self.assertFalse(store.valid_pid("a/b"))
        self.assertFalse(store.valid_pid("CON"))
        self.assertFalse(store.valid_pid("name."))
        self.assertFalse(store.valid_pid(""))

    def test_duplicate_title_gets_suffix(self):
        root = Path(tempfile.mkdtemp(prefix="snevol-dup-"))
        old = store.PROJECTS_DIR
        try:
            store.PROJECTS_DIR = root
            a = store.create("重名书", "")
            b = store.create("重名书", "")
            self.assertEqual(a.id, "重名书")
            self.assertEqual(b.id, "重名书-2")
            self.assertTrue((root / "重名书" / "project.json").exists())
        finally:
            store.PROJECTS_DIR = old
            shutil.rmtree(root, ignore_errors=True)


class MigrationTest(unittest.TestCase):
    def test_legacy_projects_copied_by_title(self):
        base = Path(tempfile.mkdtemp(prefix="snevol-mig-"))
        legacy = base / "old"
        target = base / "new"
        (legacy / "project-11111").mkdir(parents=True)
        (legacy / "project-11111" / "project.json").write_text(
            json.dumps({"id": "project-11111", "title": "门后"}, ensure_ascii=False),
            encoding="utf-8")
        (legacy / "project-11111" / "chapters").mkdir()
        (legacy / "project-11111" / "chapters" / "ch001.md").write_text("正文", encoding="utf-8")

        old_pd, old_home = store.PROJECTS_DIR, store.HOME_DIR
        try:
            store.PROJECTS_DIR = target
            store.HOME_DIR = legacy.parent
            # HOME_DIR/projects 就是 legacy
            legacy.rename(legacy.parent / "projects")
            store.ensure_projects_dir()
            self.assertTrue((target / "门后" / "project.json").exists())
            self.assertTrue((target / "门后" / "chapters" / "ch001.md").exists())
        finally:
            store.PROJECTS_DIR = old_pd
            store.HOME_DIR = old_home
            shutil.rmtree(base, ignore_errors=True)


class RenameDeleteTest(unittest.TestCase):
    def test_rename_moves_dir_and_id(self):
        p = store.create("改名前", "")
        ch = store.add_chapter(p.id, "第一章")
        store.write_chapter(p.id, ch.id, "正文内容")
        new = store.rename_project(p.id, "改名后")
        self.assertEqual(new.id, "改名后")
        self.assertFalse((store.PROJECTS_DIR / "改名前").exists())
        self.assertTrue((store.PROJECTS_DIR / "改名后" / "project.json").exists())
        self.assertEqual(store.read_chapter("改名后", ch.id), "正文内容")
        self.assertIsNone(store.get("改名前"))

    def test_rename_to_same_name_keeps_dir(self):
        p = store.create("同名书", "")
        same = store.rename_project(p.id, "同名书")
        self.assertEqual(same.id, p.id)
        self.assertTrue((store.PROJECTS_DIR / p.id).exists())

    def test_delete_chapter_removes_file(self):
        p = store.create("删章书", "")
        ch = store.add_chapter(p.id, "要删的章")
        store.write_chapter(p.id, ch.id, "一些字")
        self.assertTrue(store.delete_chapter(p.id, ch.id))
        self.assertEqual(store.get(p.id).chapters, [])
        self.assertFalse(store.chapter_path(p.id, ch.id).exists())
        self.assertFalse(store.delete_chapter(p.id, ch.id))


class IdRepairTest(unittest.TestCase):
    def test_dir_name_wins(self):
        """迁移后 project.json 里的旧 id 必须被目录名纠正，否则点了 404。"""
        root = Path(tempfile.mkdtemp(prefix="snevol-repair-"))
        try:
            store.PROJECTS_DIR = root
            d = root / "门后"
            d.mkdir(parents=True)
            (d / "project.json").write_text(
                json.dumps({"id": "project-67778", "title": "门后",
                            "chapters": [], "characters": [], "volumes": []},
                           ensure_ascii=False),
                encoding="utf-8")
            store._repair_ids()
            self.assertEqual(json.loads((d / "project.json").read_text("utf-8"))["id"], "门后")
            self.assertIsNotNone(store.get("门后"))
        finally:
            shutil.rmtree(root, ignore_errors=True)


class UsageScopeTest(unittest.TestCase):
    def test_usage_filtered_by_project(self):
        db.record_run(task="agent", provider="p", model="m", input_tokens=100,
                      output_tokens=10, project_id="书甲")
        db.record_run(task="agent", provider="p", model="m", input_tokens=200,
                      output_tokens=20, project_id="书乙")
        a = db.usage_summary(days=0, project_id="书甲")
        self.assertEqual(a["total"]["inp"], 100)
        self.assertEqual(a["total"]["calls"], 1)
        both = db.usage_summary(days=0)
        self.assertGreaterEqual(both["total"]["inp"], 300)


if __name__ == "__main__":
    unittest.main(verbosity=2)
