"""模型偏好的读写：字段校验、落盘、档位 → token 预算。"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_HOME = Path(tempfile.mkdtemp(prefix="snevol-prefs-"))
os.environ["SNEVOL_HOME"] = str(_HOME)
sys.path.insert(0, str(ROOT / "engine"))

from snevol.store import prefs  # noqa: E402


def tearDownModule() -> None:
    shutil.rmtree(_HOME, ignore_errors=True)


class PrefsTest(unittest.TestCase):
    def test_defaults(self):
        p = prefs.get_model("nobody/none")
        self.assertEqual(p.ctx, "300k")
        self.assertEqual(p.effort, "")
        # 0 = 不限制。长任务不该被单轮 token 上限硬掐断
        self.assertEqual(prefs.budget_for("nobody/none"), 0)

    def test_set_and_reload(self):
        prefs.set_model("acme/big", ctx="1m", effort="high")
        # 档位现在只管上下文窗口（圆饼分母），不再兼管预算
        self.assertEqual(prefs.budget_for("acme/big"), 0)
        # 重新读文件，确认真的落盘了
        again = prefs.load()
        self.assertEqual(again.models["acme/big"].ctx, "1m")
        self.assertEqual(again.models["acme/big"].effort, "high")

    def test_partial_update_keeps_other_field(self):
        prefs.set_model("acme/two", ctx="1m", effort="high")
        prefs.set_model("acme/two", effort="low")
        p = prefs.get_model("acme/two")
        self.assertEqual(p.ctx, "1m")     # 只改强度，档位不能被抹掉
        self.assertEqual(p.effort, "low")

    def test_clear_effort(self):
        prefs.set_model("acme/big", effort="")
        self.assertEqual(prefs.get_model("acme/big").effort, "")

    def test_invalid_values_rejected(self):
        with self.assertRaises(Exception):
            prefs.set_model("acme/big", ctx="42k")
        with self.assertRaises(Exception):
            prefs.set_model("acme/big", effort="max")

    def test_empty_ref(self):
        with self.assertRaises(ValueError):
            prefs.set_model("  ")


if __name__ == "__main__":
    unittest.main(verbosity=2)
