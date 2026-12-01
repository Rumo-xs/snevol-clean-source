"""模型上下文窗口的单一来源。

为什么要这张表：本机两个网关注册出来的模型目录（DSH 的 407 条、JetHub 的 196 条）
**都不带 ctx 字段**。以前一律填 131072，后果是 1M 窗口的 glm-5.3 / deepseek-v4
在 `Registry.candidates(tokens_hint=…)` 里被当成小窗模型筛掉 —— 长篇场景下这等于
把最能用的模型排除在外，而界面上只表现为"没有满足条件的模型"。

数值取自 WorkBuddy 上游的模型声明（dsh-workbuddy-connect 的 catalog.ts 抓取值），
按「模型名片段」匹配，最长前缀优先。取不到就退回保守值，宁可小也不要虚高。
"""

from __future__ import annotations

# (片段, ctx_in, ctx_out)。片段按长度降序匹配，保证 glm-5.3-flash 不被 glm-5.3 抢走。
_LIMITS: tuple[tuple[str, int, int], ...] = (
    ("glm-5.3-flash", 200_000, 48_000),
    ("glm-5v-turbo", 200_000, 64_000),
    ("glm-5.3", 1_000_000, 48_000),
    ("glm-5.2", 1_000_000, 48_000),
    ("glm-5.1", 200_000, 48_000),
    ("glm-5.0", 200_000, 48_000),
    ("glm-4.7", 200_000, 32_000),
    ("glm-4.6", 200_000, 32_000),
    ("kimi-k3.1", 1_000_000, 32_000),
    ("kimi-k3", 1_000_000, 32_000),
    ("kimi-k2", 256_000, 32_000),
    ("minimax-m3", 512_000, 128_000),
    ("minimax-m2", 200_000, 64_000),
    ("deepseek-v4", 1_000_000, 50_000),
    ("deepseek-v3", 163_840, 32_000),
    ("hy4", 200_000, 64_000),
    ("hy3", 192_000, 64_000),
    ("mimo-v2", 262_144, 65_536),
    ("qwen", 262_144, 32_768),
    ("step-5", 128_000, 32_000),
)
_FALLBACK = (128_000, 32_000)

# 长片段优先，避免子串互相吃掉
_ORDERED = tuple(sorted(_LIMITS, key=lambda row: len(row[0]), reverse=True))


def limits(model_id: str) -> tuple[int, int]:
    """按模型名推断 (ctx_in, ctx_out)。匹配宽松：带渠道前缀的 `buddy/glm-5.3` 也认。"""
    name = model_id.lower()
    for hint, ctx_in, ctx_out in _ORDERED:
        if hint in name:
            return ctx_in, ctx_out
    return _FALLBACK
