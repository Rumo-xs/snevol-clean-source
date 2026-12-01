"""改写链路的三条硬约束（Python 引擎侧）。

对应 2026-11-14 那次「只改少量内容却烧了 93 万 token」暴露的缺陷。
Dart 侧同一套判据见 engine_dart/bin/writeflow_test.dart —— 两边必须同时过，
否则换引擎就会悄悄退回旧的烧钱行为。
"""

from __future__ import annotations

import asyncio
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-writeflow-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.agent import run_ledger, tools  # noqa: E402
from snevol.project import store as ps  # noqa: E402


def chapter_text(paras: int, tag: int = 0) -> str:
    return "\n".join(
        f"第{i + 1}段：他把窗推开，雨声一下子涌进来，桌面的纸被风掀起一角。"
        for i in range(paras)
    ) + f"\n（第 {tag} 号）"


def run(pid: str, name: str, **args) -> str:
    return asyncio.run(tools.execute(pid, name, args))


class WriteFlowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pid = ps.create("验收书", "一个人回到旧宅。").id
        cls.ch1 = ps.add_chapter(cls.pid, "第一章 雨夜").id
        cls.ch2 = ps.add_chapter(cls.pid, "第二章 门后").id
        # ch1 必须超过 MAX_READ_CHARS，否则验不到分页
        cls.long = chapter_text(260, 1)
        ps.write_chapter(cls.pid, cls.ch1, cls.long)
        ps.write_chapter(cls.pid, cls.ch2, chapter_text(40, 2))

    # ── read_chapter：不腰斩、写清范围、留续读入口 ──
    def test_read_reports_range_and_offset(self):
        out = run(self.pid, "read_chapter", chapter_id=self.ch1)
        full = len(ps.read_chapter(self.pid, self.ch1))
        self.assertIn(f"全章 {full} 字", out.split("\n")[0])
        self.assertIn("本次显示第 0–", out.split("\n")[0])
        self.assertIn("可用 offset=", out)
        # 不变式：单次回传不能超过 runner 的截断长度，否则提示行会被一起切掉
        self.assertLessEqual(len(out), tools.TOOL_RESULT_CHARS)

    def test_read_continuation_covers_whole_chapter(self):
        full = ps.read_chapter(self.pid, self.ch1)
        first = run(self.pid, "read_chapter", chapter_id=self.ch1)
        offset = int(first.rsplit("offset=", 1)[1].split(" ")[0])
        rest = run(self.pid, "read_chapter", chapter_id=self.ch1, offset=offset)
        self.assertNotIn("可用 offset=", rest)
        body1 = first.split("\n\n", 1)[1].rsplit("\n…（还有", 1)[0]
        body2 = rest.split("\n\n", 1)[1]
        self.assertEqual(len(body1) + len(body2), len(full))

    # ── patch：改一句就只发一句 ──
    def test_patch_replaces_only_snippet(self):
        pid = ps.create("patch书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        src = chapter_text(40, 7)
        ps.write_chapter(pid, cid, src)
        out = run(pid, "write_chapter", chapter_id=cid, mode="patch",
                  old="第7段：他把窗推开", new="第7段：他把窗推开了")
        self.assertTrue(out.startswith("已 patch"), out)
        after = ps.read_chapter(pid, cid)
        self.assertIn("第7段：他把窗推开了", after)
        self.assertEqual(len(after), len(src) + 1)
        self.assertIn("改动处：", out)

    def test_patch_rejects_missing_snippet(self):
        pid = ps.create("patch缺书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        src = chapter_text(10, 8)
        ps.write_chapter(pid, cid, src)
        out = run(pid, "write_chapter", chapter_id=cid, mode="patch",
                  old="这句原文里没有", new="x")
        self.assertTrue(out.startswith("错误：原文里找不到"), out)
        self.assertEqual(ps.read_chapter(pid, cid), src)

    def test_patch_rejects_ambiguous_snippet(self):
        pid = ps.create("patch重书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        src = chapter_text(10, 9)
        ps.write_chapter(pid, cid, src)
        out = run(pid, "write_chapter", chapter_id=cid, mode="patch",
                  old="他把窗推开", new="x")
        self.assertTrue(out.startswith("错误：old 片段在原文里出现多次"), out)
        self.assertEqual(ps.read_chapter(pid, cid), src)

    # ── replace 护栏：不许把长章覆盖成一小段 ──
    def test_replace_guard_blocks_short_overwrite(self):
        pid = ps.create("护栏书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        src = chapter_text(60, 10)
        ps.write_chapter(pid, cid, src)
        out = run(pid, "write_chapter", chapter_id=cid, mode="replace",
                  content="很短的一段。")
        self.assertTrue(out.startswith("拒绝写入："), out)
        self.assertEqual(ps.read_chapter(pid, cid), src)

    def test_replace_allows_full_rewrite(self):
        pid = ps.create("放行书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        ps.write_chapter(pid, cid, chapter_text(60, 11))
        long_new = chapter_text(70, 12)
        out = run(pid, "write_chapter", chapter_id=cid, mode="replace",
                  content=long_new)
        self.assertTrue(out.startswith("已写入"), out)
        self.assertEqual(ps.read_chapter(pid, cid), long_new)

    # ── 回执带首尾摘录：省掉「写一次必读一次」 ──
    def test_receipt_has_head_tail(self):
        pid = ps.create("回执书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        out = run(pid, "write_chapter", chapter_id=cid, mode="append",
                  content=chapter_text(10, 13))
        self.assertIn("开头：", out)
        self.assertIn("结尾：", out)
        self.assertIn("全章现有", out)

    # ── 摘要：小改保留、大改才作废 ──
    def test_summary_survives_small_edit(self):
        pid = ps.create("摘要书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        ps.write_chapter(pid, cid, chapter_text(40, 14))
        ps.set_summary(pid, cid, "原摘要：改一句台词不该让它消失")
        run(pid, "write_chapter", chapter_id=cid, mode="patch",
            old="第3段：他把窗推开", new="第3段：他把窗推开了一点点")
        self.assertIn("不该让它消失", ps.get(pid).chapter(cid).summary)

    def test_summary_dropped_on_big_edit(self):
        pid = ps.create("摘要大书", "").id
        cid = ps.add_chapter(pid, "第一章").id
        src = chapter_text(40, 15)
        ps.write_chapter(pid, cid, src)
        ps.set_summary(pid, cid, "原摘要")
        shrunk = "改" * (len(src) * 7 // 10)
        out = run(pid, "write_chapter", chapter_id=cid, mode="replace",
                  content=shrunk)
        self.assertTrue(out.startswith("已写入"), out)
        self.assertEqual(ps.get(pid).chapter(cid).summary, "")

    # ── 工具描述必须把 patch 摆在最前，否则模型不会用 ──
    def test_tool_schema_mentions_patch(self):
        spec = next(t for t in tools.TOOLS if t["function"]["name"] == "write_chapter")
        desc = spec["function"]["description"]
        self.assertIn("patch", desc)
        props = spec["function"]["parameters"]["properties"]
        self.assertIn("old", props)
        self.assertIn("new", props)
        # content 不再是必填：patch 用它自己的 old/new
        self.assertNotIn("content", spec["function"]["parameters"]["required"])


class RunLedgerTest(unittest.TestCase):
    """任务台账：给一次运行一个「单元」概念。

    对应 engine_dart/bin/writeflow_test.dart 的 ledger 那一段 —— 两边判据
    必须一致，否则换个引擎就退回旧的烧钱行为。
    """

    @staticmethod
    def _try(lb, cid, mode, *, landed=True):
        block = lb.allow_write(cid, mode)
        if block is None:
            lb.record_write(cid, mode, ok=landed)
        return block

    def test_overwrite_cap(self):
        lb = run_ledger.RunLedger()
        for i in range(run_ledger.MAX_CHAPTER_OVERWRITES):
            self.assertIsNone(self._try(lb, "ch043", "replace"), f"第 {i + 1} 次该放行")
        block = lb.allow_write("ch043", "replace")
        self.assertIsNotNone(block)
        self.assertIn("mode=patch", block)
        self.assertIn("判断标准没进上下文", block)
        # 被拦的那次不额外计数
        self.assertEqual(lb.overwrites["ch043"], run_ledger.MAX_CHAPTER_OVERWRITES)

    def test_blocked_attempts_do_not_consume_quota(self):
        """没落库的尝试不占额度 —— e2e 探针发现的坑。"""
        lb = run_ledger.RunLedger()
        for _ in range(5):
            self._try(lb, "ch050", "replace", landed=False)
        self.assertEqual(lb.overwrites.get("ch050", 0), 0)
        self.assertNotIn("ch050", lb.touched)
        # 之后仍然可以正常写满额度
        for i in range(run_ledger.MAX_CHAPTER_OVERWRITES):
            self.assertIsNone(self._try(lb, "ch050", "replace"), f"第 {i + 1} 次该放行")

    def test_append_cap(self):
        lb = run_ledger.RunLedger()
        for i in range(run_ledger.MAX_CHAPTER_APPENDS):
            self.assertIsNone(self._try(lb, "ch076", "append"), f"第 {i + 1} 次该放行")
        block = lb.allow_write("ch076", "append")
        self.assertIsNotNone(block)
        self.assertIn("打算写到多少字", block)

    def test_patch_never_capped(self):
        lb = run_ledger.RunLedger()
        for i in range(10):
            self.assertIsNone(self._try(lb, "ch070", "patch"), f"第 {i + 1} 次该放行")
        self.assertEqual(lb.patches["ch070"], 10)
        self.assertEqual(lb.overwrites.get("ch070", 0), 0)

    def test_landed_prefixes(self):
        self.assertTrue(run_ledger.landed("已写入 ch001，本次 900 字"))
        self.assertTrue(run_ledger.landed("已 patch ch001：12 字 → 13 字"))
        self.assertFalse(run_ledger.landed("拒绝写入：本次 content 只有 7 字"))
        self.assertFalse(run_ledger.landed("已拦下，**没有写入**。"))
        self.assertFalse(run_ledger.landed("错误：找不到章节 ch999"))

    def test_describe(self):
        lb = run_ledger.RunLedger()
        self._try(lb, "ch043", "replace")
        self._try(lb, "ch043", "replace")
        self._try(lb, "ch043", "patch")
        self._try(lb, "ch070", "append")
        board = lb.describe(step=12, pending=["ch076"])
        self.assertIn("ch043", board)
        self.assertIn("整章覆盖 2", board)
        self.assertIn("patch 1", board)
        self.assertIn("ch076：还没动", board)
        self.assertIn("还剩 1 章", board)
        self.assertIn("第 12 步", board)
        self.assertEqual(run_ledger.RunLedger().describe(), "")

    # ── 连续读 ──
    #
    # 实测轮 54–58 连着 read_chapter 四次才动笔、轮 60–61 又连读两次。
    # 96 次调用里 22 次是这类重读（23%），比整章重掷更常见 —— 只提醒、不拦截。
    def test_read_streak_nudge(self):
        lb = run_ledger.RunLedger()
        self.assertIsNone(lb.read_nudge)
        lb.note_read()
        self.assertIsNone(lb.read_nudge)
        lb.note_read()
        self.assertIsNone(lb.read_nudge, "翻页连着读两章是正常的")
        lb.note_read()
        nudge = lb.read_nudge
        self.assertIsNotNone(nudge)
        self.assertIn("连着第 3 次读", nudge)
        self.assertIn("缺的不是材料，是决定", nudge)
        self.assertIn("mode=patch", nudge)
        self.assertEqual(lb.read_streak, 3)
        # 软提醒在 3 / 6 次，硬停在其后
        self.assertEqual(run_ledger.READ_STREAK_LIMIT, 8)
        self.assertGreater(run_ledger.READ_STREAK_LIMIT, 6)

    def test_read_streak_hot(self):
        """硬停不能只看「读了多少次」：通读 30 章也是一直读、一个字没写。"""
        lb = run_ledger.RunLedger()
        for i in range(1, 9):
            lb.note_read(f"ch{i:03d}")
        self.assertEqual(lb.read_streak, 8)
        self.assertEqual(lb.streak_hot_reads, 1, "通读时每章只读一次")
        self.assertFalse(
            lb.read_streak >= run_ledger.READ_STREAK_LIMIT
            and lb.streak_hot_reads >= run_ledger.READ_STREAK_HOT,
            "通读不该触发硬停")

        lb = run_ledger.RunLedger()
        for i in range(3):
            lb.note_read("ch043")
        self.assertEqual(lb.streak_hot_reads, 3)
        self.assertEqual(lb.streak_hot_chapter, "ch043")
        lb.record_write("ch043", "patch")
        self.assertEqual(lb.streak_hot_reads, 0)

    def test_read_streak_reset_by_write(self):
        lb = run_ledger.RunLedger()
        for _ in range(3):
            lb.note_read()
        self.assertIsNotNone(lb.read_nudge)
        # 没落库的写不算动笔：正文一个字都没变，仍是在打转
        lb.record_write("ch043", "replace", ok=False)
        self.assertEqual(lb.read_streak, 3)
        # 软提醒在 3 / 6 次，硬停在其后
        self.assertEqual(run_ledger.READ_STREAK_LIMIT, 8)
        self.assertGreater(run_ledger.READ_STREAK_LIMIT, 6)

    def test_read_streak_hot(self):
        """硬停不能只看「读了多少次」：通读 30 章也是一直读、一个字没写。"""
        lb = run_ledger.RunLedger()
        for i in range(1, 9):
            lb.note_read(f"ch{i:03d}")
        self.assertEqual(lb.read_streak, 8)
        self.assertEqual(lb.streak_hot_reads, 1, "通读时每章只读一次")
        self.assertFalse(
            lb.read_streak >= run_ledger.READ_STREAK_LIMIT
            and lb.streak_hot_reads >= run_ledger.READ_STREAK_HOT,
            "通读不该触发硬停")

        lb = run_ledger.RunLedger()
        for i in range(3):
            lb.note_read("ch043")
        self.assertEqual(lb.streak_hot_reads, 3)
        self.assertEqual(lb.streak_hot_chapter, "ch043")
        lb.record_write("ch043", "patch")
        self.assertEqual(lb.streak_hot_reads, 0)
        lb.record_write("ch043", "patch")
        self.assertEqual(lb.read_streak, 0)
        self.assertIsNone(lb.read_nudge)

    def test_describe_reports_read_streak(self):
        """只读过、一个字没写也要报 —— 那正是「打转」最常见的形态。"""
        lb = run_ledger.RunLedger()
        for _ in range(3):
            lb.note_read()
        board = lb.describe(step=5)
        self.assertTrue(board, "纯重读不能什么都不报")
        self.assertIn("连着读 3 次", board)
        self.assertEqual(run_ledger.RunLedger().describe(), "")


class StagesTest(unittest.TestCase):
    """工作单：认得出「这次动哪几章」才谈得上逐章收口。"""

    class _Ch:
        def __init__(self, cid):
            self.id = cid

    CHS = [_Ch("ch043"), _Ch("ch070"), _Ch("ch076")]

    def ids(self, text):
        return run_ledger.chapters_in_instruction(self.CHS, text)

    def test_forms(self):
        self.assertEqual(self.ids("把 ch043 的结尾改一下"), ["ch043"])
        self.assertEqual(self.ids("CH-76 那段重写"), ["ch076"])
        self.assertEqual(self.ids("第43章里加一段"), ["ch043"])
        self.assertEqual(self.ids("第43、70、76章都插入一段亲密戏"),
                         ["ch043", "ch070", "ch076"])
        self.assertEqual(self.ids("第43-45章统一改口吻"), ["ch043"])

    def test_book_order_and_dedup(self):
        self.assertEqual(self.ids("先改第76章，再改第43章"), ["ch043", "ch076"])
        self.assertEqual(self.ids("第43章和 ch043 都改"), ["ch043"])

    def test_no_guess(self):
        self.assertEqual(self.ids("把整体节奏收紧一点"), [])
        self.assertEqual(self.ids("第99章重写"), [])

    def test_stage_hint(self):
        hint = run_ledger.stage_hint(["ch043", "ch070", "ch076"])
        self.assertIn("涉及 3 章", hint)
        self.assertIn("ch043 → ch070 → ch076", hint)
        self.assertIn("一章做完再动下一章", hint)
        self.assertIn("mode=patch", hint)
        self.assertIn("一章最多重写一次", hint)
        self.assertIn("不用再读回来确认", hint)
        self.assertIn("write_chapters", hint)
        self.assertEqual(run_ledger.stage_hint([]), "")
        # 单章是即时活，不该被工作单稀释
        self.assertEqual(run_ledger.stage_hint(["ch043"]), "")


if __name__ == "__main__":
    unittest.main()
