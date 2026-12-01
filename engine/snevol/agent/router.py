"""路由：哪些指令不该让主代理自己扛。

上一轮实测，模型不会自发委派 —— 就算提示词写了「读超过 3 章就 delegate」，
它还是自己读了 4 章。说明这件事不能靠它自觉。

这里用规则先判一遍，命中就在 system 里下硬指令，而不是软建议。
规则只覆盖「特征明显」的指令，拿不准的不碰，交给模型自己决定。
"""

from __future__ import annotations

import re
from dataclasses import dataclass

from . import subagents


@dataclass
class Route:
    agent: str
    reason: str
    confidence: float      # 0-1，低于 0.6 只提示不强制

    def directive(self) -> str:
        return (f"【路由判定】这条指令属于「{self.reason}」，"
                f"必须 delegate 给 {self.agent}（{subagents.SUBAGENTS[self.agent].name}），"
                f"不要自己动手。你只负责把它的结果整理给用户。")


# 查证类：要通读多章才查得清
_LOOKUP = re.compile(r"(通读|翻(一遍|一遍全|遍)|查清|查一下|确认一下|哪些章|哪几章|"
                     r"所有(提到|出现)|出现过几次|前后(有没|是否)有变化|梳理)")
_WRITE = re.compile(r"(写(一|个|段|整|一下)?[^，。]{0,12}(\d{3,5}|三千|两千|一千)\s*字|"
                    r"续写|起草|写一章|写个开头|扩写|把这段写成)")
_REVIEW = re.compile(r"(审(一遍|一下|阅)|检查(一下|一遍)?(有没|是否)|挑(错|毛病)|"
                     r"有没(有)?(硬伤|矛盾|问题)|校对)")
_PLAN = re.compile(r"(规划|排(一下)?(接下来|后面)|接下来(几|三|五)章|卷纲|大纲)")


def suggest(instruction: str) -> Route | None:
    """按指令特征判断该派给谁。拿不准就返回 None，不硬猜。"""
    text = (instruction or "").strip()
    if not text:
        return None

    if _REVIEW.search(text):
        return Route("reviewer", "审阅检查", 0.85)
    if _PLAN.search(text):
        return Route("planner", "章节规划", 0.8)
    if _WRITE.search(text):
        return Route("drafter", "起草正文", 0.85)
    # 查证要同时满足：有查证动词 + 跨章意味，否则可能只是问一句话
    if _LOOKUP.search(text) and re.search(r"(全书|前文|各章|多章|所有|哪一章|哪几章)", text):
        return Route("researcher", "跨章查证", 0.8)
    return None


def system_hint(instruction: str) -> str:
    """给主代理的附加指令。命不中就返回空串，不打扰它。"""
    route = suggest(instruction)
    if route is None:
        return ""
    if route.confidence < 0.6:
        return ""
    return route.directive()
