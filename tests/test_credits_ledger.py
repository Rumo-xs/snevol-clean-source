"""积分账单的存储契约：一等一条、差值为消耗、按账号聚合。

不测上游（那要真凭据、还慢），只测「拿到 before/after 之后怎么落库、怎么查回来」——
这段逻辑错了，界面上的数字就是错的（今天已经用 truncate 的列表求和栽过一次）。
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-credit-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.store import db  # noqa: E402


class CreditLedgerTest(unittest.TestCase):
    def setUp(self):
        db.connect()

    def test_ledger_records_delta_and_aggregates(self):
        run_id = db.record_run(task="chat", provider="codebuddy", model="buddy/hy3",
                               input_tokens=100, output_tokens=50, project_id="书A")
        self.assertGreater(run_id, 0)

        db.put_ledger(run_id=run_id, channel="buddy", account_id="acc-1",
                      nickname="空", provider="codebuddy", model="buddy/hy3",
                      task="chat", project_id="书A", before_amt=1000, after_amt=987.5)

        entry = db.run_credits(run_id)
        self.assertIsNotNone(entry)
        self.assertAlmostEqual(entry["used"], 12.5, places=2)
        self.assertEqual(entry["account_id"], "acc-1")

        page = db.credit_ledger(channel="buddy", account_id="acc-1")
        self.assertEqual(page["count"], 1)
        self.assertAlmostEqual(page["total_used"], 12.5, places=2)
        self.assertEqual(page["entries"][0]["nickname"], "空")

    def test_unknown_run_returns_none(self):
        self.assertIsNone(db.run_credits(999999))

    def test_snapshot_upsert_keeps_latest(self):
        db.put_snapshot("buddy", "acc-2", "时夏蝉鸣", 3000)
        db.put_snapshot("buddy", "acc-2", "时夏蝉鸣", 2900.5)
        snap = db.get_snapshot("buddy", "acc-2")
        self.assertIsNotNone(snap)
        self.assertAlmostEqual(snap["available"], 2900.5, places=2)

    def test_ledger_filter_isolated_by_account(self):
        # 自成一体：两条 acc-3 + 一条 acc-9，互不串味（不依赖其它用例先跑）
        db.put_ledger(run_id=0, channel="buddy", account_id="acc-3", nickname="x",
                      provider="p", model="m", task="chat", project_id="",
                      before_amt=10, after_amt=8)
        db.put_ledger(run_id=0, channel="buddy", account_id="acc-3", nickname="x",
                      provider="p", model="m", task="chat", project_id="",
                      before_amt=8, after_amt=7)
        db.put_ledger(run_id=0, channel="buddy", account_id="acc-9", nickname="y",
                      provider="p", model="m", task="chat", project_id="",
                      before_amt=5, after_amt=4.5)
        page = db.credit_ledger(channel="buddy", account_id="acc-3")
        self.assertEqual(page["count"], 2)
        self.assertAlmostEqual(page["total_used"], 3.0, places=2)
        other = db.credit_ledger(channel="buddy", account_id="acc-9")
        self.assertEqual(other["count"], 1)
        self.assertAlmostEqual(other["total_used"], 0.5, places=2)


class SettleTest(unittest.TestCase):
    """差分逻辑：used 累加优先，余额兜底。

    上游用替身（monkeypatch `_read_balances`），只验"拿到两个数之后怎么算"——
    这段错了，界面上的数字就是错的。
    """

    def setUp(self):
        db.connect()
        from snevol.llm import credits
        self.credits = credits
        self._orig = credits._read_balances
        db.put_snapshot("chan-u", "acc-u", "空", 1000.0, 500.0)

    def tearDown(self):
        self.credits._read_balances = self._orig

    def _fake(self, available: float, used: float):
        self.credits._read_balances = lambda ch: [{
            "account_id": "acc-u", "nickname": "空",
            "available": available, "used_total": used,
        }]

    def _run(self):
        return db.record_run(task="chat", provider="codebuddy", model="m", project_id="")

    def _settle(self, rid):
        return self.credits.settle(run_id=rid, channel="chan-u", account_nickname="空",
                                   provider="codebuddy", model="m", task="chat",
                                   project_id="")

    def test_used_delta_is_preferred_even_when_balance_rose(self):
        # 期间签到让余额涨了 500，但 used 只涨了 12.5 → 就该记 12.5，不能放弃本轮
        self._fake(1500.0, 512.5)
        rid = self._run()
        out = self._settle(rid)
        self.assertIsNotNone(out)
        self.assertAlmostEqual(out["used"], 12.5, places=2)
        entry = db.run_credits(rid)
        self.assertIsNotNone(entry)
        self.assertEqual(entry["account_id"], "acc-u")

    def test_falls_back_to_balance_when_used_unknown(self):
        # 没有 used 的渠道：快照存 -1 哨兵 → 退回余额差
        db.put_snapshot("chan-v", "acc-v", "旧", 100.0, None)
        self.credits._read_balances = lambda ch: [{
            "account_id": "acc-v", "nickname": "旧", "available": 90.0, "used_total": 0.0,
        }]
        rid = self._run()
        out = self.credits.settle(run_id=rid, channel="chan-v", account_nickname="旧",
                                  provider="p", model="m", task="chat", project_id="")
        self.assertIsNotNone(out)
        self.assertAlmostEqual(out["used"], 10.0, places=2)

    def test_no_baseline_records_nothing(self):
        self.credits._read_balances = lambda ch: [{
            "account_id": "acc-z", "nickname": "谁", "available": 10.0, "used_total": 3.0,
        }]
        rid = self._run()
        self.assertIsNone(self.credits.settle(
            run_id=rid, channel="chan-none", account_nickname="谁", provider="p",
            model="m", task="chat", project_id=""))
        self.assertIsNone(db.run_credits(rid))

    def test_zero_delta_is_not_recorded(self):
        # 这一轮没有净消耗：不写 0 分账单，免得账单里刷一排 0
        self._fake(1000.0, 500.0)
        rid = self._run()
        self.assertIsNone(self._settle(rid))

    def test_pool_rows_are_visible_on_account_cards(self):
        """走网关的账单记在 `account_id='*'` 上，账号卡也得看得见。

        否则症状是「积分明明被扣了，点开每个账号的账单都是空的」——
        宿主内部选号，本来就分不到具体账号，藏起来只会更莫名其妙。
        （用独立渠道，避免和上面的 acc-1 抢同一条 where 条件）
        """
        rid = db.record_run(task="agent", provider="jethub", model="gemini/x",
                            input_tokens=10, output_tokens=5, project_id="p1")
        db.put_ledger(run_id=rid, channel="gemini", account_id="*",
                      nickname="gemini 全部账号", provider="jethub", model="gemini/x",
                      task="agent", project_id="p1", before_amt=100.0, after_amt=90.0)

        loose = db.credit_ledger(channel="gemini", account_id="gemini-a")
        self.assertEqual(loose["count"], 1, "整池账单没带到账号卡上")
        self.assertEqual(loose["entries"][0]["account_id"], "*")

        strict = db.credit_ledger(channel="gemini", account_id="gemini-a",
                                  include_pool=False)
        self.assertEqual(strict["count"], 0, "严格模式下不该混入整池账单")


if __name__ == "__main__":
    unittest.main()
