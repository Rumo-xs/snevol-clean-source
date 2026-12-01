"""项目会话：落盘、历史裁剪、提示语。"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-chat-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.project import chat  # noqa: E402
from snevol.project import store as ps  # noqa: E402


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class ChatTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pid = ps.create("会话书", "").id

    def setUp(self):
        chat.clear(self.pid)

    def test_append_and_reload(self):
        chat.append(self.pid, "把第一章的伏笔收一下", answer="收好了两处。",
                    steps=[{"type": "tool_call", "name": "read_chapter",
                            "detail": "chapter_id=ch001"}], model="m")
        data = chat.load(self.pid)
        self.assertEqual(len(data.turns), 1)
        self.assertEqual(data.turns[0].instruction, "把第一章的伏笔收一下")
        self.assertEqual(data.turns[0].steps[0].name, "read_chapter")

    def test_history_pairs(self):
        chat.append(self.pid, "第一问", answer="第一答")
        chat.append(self.pid, "第二问", answer="第二答")
        hist = chat.prompt_history(self.pid)
        self.assertEqual([h["role"] for h in hist],
                         ["user", "assistant", "user", "assistant"])
        self.assertEqual(hist[-1]["content"], "第二答")

    def test_history_skips_failed_turn(self):
        chat.append(self.pid, "失败的一轮", error="boom")
        chat.append(self.pid, "成功的一轮", answer="答")
        hist = chat.prompt_history(self.pid)
        self.assertEqual(len(hist), 2)
        self.assertEqual(hist[0]["content"], "成功的一轮")

    def test_history_budget(self):
        for i in range(20):
            chat.append(self.pid, f"第{i}问", answer="答" * 500)
        hist = chat.prompt_history(self.pid, max_turns=4, max_chars=3000)
        self.assertLessEqual(len(hist), 8)
        # 预算从最新往回算：最后一条必须是最新一轮
        self.assertEqual(hist[-1]["content"], "答" * 500)

    def test_truncation(self):
        chat.append(self.pid, "问" * 2000, answer="答" * 5000)
        hist = chat.prompt_history(self.pid)
        self.assertLessEqual(len(hist[0]["content"]), chat.HISTORY_INSTRUCTION)
        self.assertLessEqual(len(hist[1]["content"]), chat.HISTORY_ANSWER)

    def test_step_detail_kept_whole(self):
        # 会话里的步骤明细原样保存：界面上是折叠展开，截断就永远看不全
        chat.append(self.pid, "问", answer="答",
                    steps=[{"type": "tool_result", "detail": "x" * 2000}])
        step = chat.load(self.pid).turns[-1].steps[0]
        self.assertEqual(len(step.detail), 2000)

    def test_stop_reason_saved(self):
        chat.append(self.pid, "整理设定", answer="已更新角色卡，摘要还没算",
                    stop="步数保险丝（24 步）")
        turn = chat.load(self.pid).turns[-1]
        self.assertEqual(turn.stop, "步数保险丝（24 步）")
        self.assertIn("已更新角色卡", turn.answer)

    def test_delete_single_turn(self):
        chat.append(self.pid, "第一轮", answer="答一")
        chat.append(self.pid, "第二轮", answer="答二")
        turns = chat.load(self.pid).turns
        victim = turns[0].id
        self.assertTrue(chat.delete_turn(self.pid, victim))
        left = chat.load(self.pid).turns
        self.assertEqual([t.instruction for t in left], ["第二轮"])
        self.assertFalse(chat.delete_turn(self.pid, victim))

    def test_summary_and_clear(self):
        self.assertEqual(chat.summary_for_prompt(self.pid), "")
        chat.append(self.pid, "问", answer="答")
        self.assertIn("1 轮", chat.summary_for_prompt(self.pid))
        chat.clear(self.pid)
        self.assertEqual(chat.load(self.pid).turns, [])

    def test_turn_cap(self):
        old = chat.MAX_TURNS
        try:
            chat.MAX_TURNS = 3
            for i in range(5):
                chat.append(self.pid, f"问{i}", answer="答")
            self.assertEqual(len(chat.load(self.pid).turns), 3)
        finally:
            chat.MAX_TURNS = old


if __name__ == "__main__":
    unittest.main(verbosity=2)
