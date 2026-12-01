"""压力测试入口。用法：

    python -m tests.stress.runner                 # 全部不依赖模型的轮次
    python -m tests.stress.runner --all           # 加上需要真模型的 Agent 轮次
    python -m tests.stress.runner --repeat 3      # 连跑 3 遍（持续压测，抓偶发）
    python -m tests.stress.runner --only http     # 只跑某一轮

轮次按「验什么」分，不按模块分：

    base      存储 / 并发 / 边界 / 流水线 / 长程（纯代码，秒级）
    http      真 uvicorn：鉴权、并发、大 body、畸形 JSON、SSE
    data      盘上文件被写坏之后还能不能读、能不能修
    eventloop 重活跑着的时候别的请求还活着吗
    integrity 书库体检与修复（新功能自测）
    agent     真实模型驱动的 Agent 行为（要 SNEVOL_STRESS_REAL=1 且配好厂商）
"""

from __future__ import annotations

import sys
import time

from .harness import assert_isolated, run_round

ROUNDS = {
    "base": ["t01_concurrency", "t02_boundary", "t03_restart", "t04_consistency",
             "t06_resilience", "t07_long_horizon", "t08_pipeline", "t09_style",
             "t12_health", "t13_impact", "t14_staleness"],
    "http": ["t15_http"],
    "data": ["t16_data"],
    "eventloop": ["t17_eventloop"],
    "integrity": ["t18_integrity"],
    "agent": ["t05_agent", "t10_review", "t11_subagent"],
}

DEFAULT_ORDER = ["base", "http", "data", "eventloop", "integrity"]


def main() -> int:
    argv = sys.argv[1:]
    only = ""
    if "--only" in argv:
        only = argv[argv.index("--only") + 1]
    repeat = 1
    if "--repeat" in argv:
        repeat = max(1, int(argv[argv.index("--repeat") + 1]))

    names = list(DEFAULT_ORDER)
    if "--all" in argv:
        names.append("agent")
    if only:
        if only not in ROUNDS:
            print(f"未知轮次 {only}，可选：{', '.join(ROUNDS)}")
            return 2
        names = [only]

    assert_isolated()
    failed_total = 0
    passed_total = 0
    started = time.time()
    for i in range(repeat):
        if repeat > 1:
            print(f"\n########## 第 {i + 1}/{repeat} 遍 ##########")
        for name in names:
            report = run_round(name if repeat == 1 else f"{name}-r{i + 1}", ROUNDS[name])
            passed_total += report.passed
            failed_total += report.failed

    elapsed = time.time() - started
    print(f"\n{'=' * 66}")
    print(f"合计 {passed_total} 通过 / {failed_total} 失败，用时 {elapsed:.1f}s")
    return 0 if failed_total == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
