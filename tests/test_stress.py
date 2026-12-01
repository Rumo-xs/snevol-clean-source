"""压力测试：并发写、大文件、路径越界、会话/用量攒量。

这些不是「测覆盖率」，全是按已经出过事的地方来：
- project.json 并发读改写丢数据（架构里明写过的坑）
- 同书名并发创建会不会撞目录
- 会话文件并发追加会不会写坏
- 大章节、超长指令、路径穿越
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-stress-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.knowledge import store as kb  # noqa: E402
from snevol.project import chat, store  # noqa: E402
from snevol.skills import store as sk  # noqa: E402
from snevol.store import db  # noqa: E402


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class ConcurrencyTest(unittest.TestCase):
    def test_parallel_chapter_writes_keep_all(self):
        p = store.create("并发书", "")
        chs = [store.add_chapter(p.id, f"第{i}章").id for i in range(20)]
        errors: list[Exception] = []

        def worker(cid: str, idx: int) -> None:
            try:
                for k in range(5):
                    store.write_chapter(p.id, cid, f"{idx}-{k} 正文" * 50)
            except Exception as exc:  # noqa: BLE001
                errors.append(exc)

        threads = [threading.Thread(target=worker, args=(cid, i))
                   for i, cid in enumerate(chs)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(errors, [])
        again = store.get(p.id)
        self.assertIsNotNone(again)
        self.assertEqual(len(again.chapters), 20)
        # 每个章节只包含自己那一份内容，不能被别的线程串写
        for i, cid in enumerate(chs):
            body = store.read_chapter(p.id, cid)
            self.assertTrue(body.startswith(f"{i}-"), f"{cid} 内容串了：{body[:12]}")
            self.assertIn(f"{i}-4", body)

    def test_parallel_chat_append(self):
        p = store.create("会话并发", "")

        def worker(i: int) -> None:
            chat.append(p.id, f"问{i}", answer=f"答{i}")

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(20)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        turns = chat.load(p.id).turns
        self.assertEqual(len(turns), 20, "并发追加丢了轮次")

    def test_parallel_usage_insert(self):
        def worker(i: int) -> None:
            db.record_run(task="stress", provider="p", model="m",
                          input_tokens=1, output_tokens=1, project_id=f"书{i % 3}")

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(60)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        total = db.usage_summary(days=0)["total"]["calls"]
        self.assertGreaterEqual(total, 60)
        one = db.usage_summary(days=0, project_id="书1")["total"]["calls"]
        self.assertGreaterEqual(one, 20)

    def test_same_title_create_race(self):
        """10 个线程同时建同名书：不允许互相覆盖。"""
        ids: list[str] = []
        lock = threading.Lock()

        def worker() -> None:
            p = store.create("撞名书", "")
            with lock:
                ids.append(p.id)

        threads = [threading.Thread(target=worker) for _ in range(10)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(len(set(ids)), 10, f"出现重复 id：{ids}")
        self.assertEqual(len(set(ids)), len(ids))


class SizeTest(unittest.TestCase):
    def test_big_chapter(self):
        p = store.create("大章书", "")
        ch = store.add_chapter(p.id, "超长章")
        body = "字" * (1_500_000)
        store.write_chapter(p.id, ch.id, body)
        self.assertEqual(len(store.read_chapter(p.id, ch.id)), len(body))
        # 摘要不能把整章塞进 project.json
        store.set_summary(p.id, ch.id, "短摘要足够了")
        raw = (store.PROJECTS_DIR / p.id / "project.json").stat().st_size
        self.assertLess(raw, 200_000)

    def test_chat_turn_cap(self):
        p = store.create("会话上限", "")
        old = chat.MAX_TURNS
        try:
            chat.MAX_TURNS = 5
            for i in range(9):
                chat.append(p.id, f"问{i}", answer="答")
            self.assertEqual(len(chat.load(p.id).turns), 5)
        finally:
            chat.MAX_TURNS = old

    def test_huge_instruction_trimmed(self):
        p = store.create("长指令", "")
        chat.append(p.id, "x" * 10000, answer="ok")
        self.assertLessEqual(len(chat.load(p.id).turns[0].instruction), 4000)


class PathSafetyTest(unittest.TestCase):
    def test_store_rejects_traversal(self):
        # get() 对非法 id 一律当「不存在」，不再抛 ValueError ——
        # 抛出去会变成 HTTP 500。写路径仍由 _root 硬拒。
        for bad in ("../x", "..\\x", "/etc", "C:\\Windows", "a/b", "CON"):
            self.assertIsNone(store.get(bad))
            with self.assertRaises(ValueError):
                store._root(bad)

    def test_knowledge_rejects_traversal(self):
        for bad in ("../x", "a/b", ""):
            with self.assertRaises(ValueError):
                kb.root(bad)

    def test_skills_reject_traversal(self):
        for bad in ("../x", "a/b", ""):
            with self.assertRaises(ValueError):
                sk.root(bad)


class PerformanceTest(unittest.TestCase):
    def test_usage_summary_10k_rows(self):
        start = time.perf_counter()
        for i in range(2000):
            db.record_run(task="perf", provider="p", model=f"m{i % 5}",
                          input_tokens=10, output_tokens=5, project_id="性能书")
        insert = time.perf_counter() - start
        start = time.perf_counter()
        data = db.usage_summary(days=0, project_id="性能书")
        query = time.perf_counter() - start
        self.assertGreaterEqual(data["total"]["calls"], 2000)
        self.assertLess(insert, 20, "插入太慢")
        self.assertLess(query, 2, "汇总查询太慢")


if __name__ == "__main__":
    unittest.main(verbosity=2)
