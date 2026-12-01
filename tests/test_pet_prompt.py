"""系统提示词与桌宠动作名单的一致性。

提示词里写了动作名，模型就会照着调。如果引擎改了一个 id 却没改提示词，
模型会照着错的名单喊，界面上什么也不会发生 —— 这种错在日志里看不出来，
所以用测试钉死。
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
os.environ.setdefault("SNEVOL_HOME", tempfile.mkdtemp(prefix="snevol-pet2-"))
sys.path.insert(0, str(ROOT / "engine"))

from snevol.agent import runner, tools  # noqa: E402


class PetPromptTest(unittest.TestCase):
    def test_提示词覆盖所有动作名(self):
        missing = [r for r in tools._PET_ROUTINES if r not in runner.AGENT_PROMPT]
        self.assertEqual(missing, [], f"提示词里缺这些动作名：{missing}")

    def test_提示词提到工具名(self):
        self.assertIn("pet_act", runner.AGENT_PROMPT)

    def test_动作名与执行白名单一致(self):
        """routine 是自由字符串（要支持逗号连播），所以校验的是"描述里列全了"。

        名单只在两处：_PET_ROUTINES 白名单，和 schema/提示词的文字说明。
        少列一个，模型就不知道有这么个动作。
        """
        spec = next(t for t in tools.TOOLS if t["function"]["name"] == "pet_act")
        desc = spec["function"]["description"]
        missing = [r for r in tools._PET_ROUTINES if r not in desc]
        self.assertEqual(missing, [], f"工具描述里缺这些动作：{missing}")

    def test_表情枚举与状态机一致(self):
        from snevol import character

        spec = next(t for t in tools.TOOLS if t["function"]["name"] == "pet_act")
        enum = set(
            spec["function"]["parameters"]["properties"]["mood"]["enum"]
        )
        self.assertEqual(enum, set(character.MOOD_ZH),
                         "schema 的 mood 枚举和 CharacterState 认识的表情不一致")

    def test_情绪线索兜底(self):
        """模型经常只顾着回答、不动她。引擎必须自己认得出这几句话。"""
        from snevol.agent.runner import _company_cue

        self.assertEqual(_company_cue("我想歇一会儿"), "pace")
        self.assertEqual(_company_cue("谢谢你"), "cheer")
        self.assertEqual(_company_cue("写不动了"), "walk_over")
        self.assertEqual(_company_cue("把这段改一下"), "", "普通指令不该触发陪伴动作")

    def test_桌宠动作按只读放行(self):
        # 未知工具默认 dangerous；她跳一下不碰数据，必须显式登记
        self.assertEqual(tools.risk_of("pet_act", {"routine": "cheer"}), "read")


if __name__ == "__main__":
    unittest.main()
