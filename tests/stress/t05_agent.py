"""Agent 能力：工具选择是否正确，该动手时动手、不该动手时别乱改。

参照 τ-bench 的做法：不看回答好不好看，看**工具轨迹**对不对。
每条用例声明 must（必须调用）和 must_not（绝不能调用）。
"""

from __future__ import annotations

import json
import time
import urllib.request

from .harness import ROOT

BASE = "http://127.0.0.1:8787"
TOKEN = "<DEV_TOKEN_PLACEHOLDER>"
MODEL = "jethub/buddy-ds-v41-flash"
PID = ""   # 由 _setup() 建一个独立测试项目，绝不碰真实书稿

WRITE_TOOLS = {"write_chapter", "create_chapter", "set_chapter_plan"}


def _setup() -> str:
    """建一个只有三章的干净项目。测试会写文件，不能拿真书稿做。"""
    global PID
    if PID:
        return PID
    from snevol.project import store

    project = store.create("压测样本")
    PID = project.id
    for i, (title, body) in enumerate([
        ("雨夜", "雨下了一夜。" + "沈砚坐在窗前，看水顺着玻璃往下爬。" * 40),
        ("来客", "门外有人。" + "他起身，走到门边，手停在门把上。" * 40),
        ("旧信", "信是三天前寄到的。" + "信封上的字迹他认得，是母亲的。" * 40),
        ("空章", ""),   # 留给写入用例：往空章里写不会被判危险操作
    ], 1):
        ch = store.add_chapter(PID, title)
        store.write_chapter(PID, ch.id, body)
    with store.transaction(PID) as p:
        p.premise = "沈砚回到旧宅，处理母亲留下的信。"
        p.characters = [
            store.Character(id="c1", name="沈砚", role="主角",
                            personality="沉默、记仇", identity="中学教师"),
            store.Character(id="c2", name="母亲", role="配角", desc="已故"),
        ]
    return PID


def _healthy() -> bool:
    try:
        with urllib.request.urlopen(f"{BASE}/health", timeout=3) as r:
            return r.status == 200
    except Exception:  # noqa: BLE001
        return False


def _agent(instruction: str, chapter_id: str = "") -> tuple[list[str], str, int]:
    _setup()
    """跑一次 agent，返回（工具名序列, 最终回复, 耗时秒）。"""
    body = json.dumps({
        "project_id": PID, "instruction": instruction,
        "model": MODEL, "chapter_id": chapter_id,
    }).encode()
    req = urllib.request.Request(f"{BASE}/v1/agent/run", data=body,
                                 headers={"x-snevol-token": TOKEN,
                                          "content-type": "application/json"})
    calls: list[str] = []
    final = ""
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=600) as resp:
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            try:
                ev = json.loads(line[5:].strip())
            except json.JSONDecodeError:
                continue
            if ev.get("type") == "tool_call":
                calls.append(ev.get("name", ""))
            elif ev.get("type") == "final":
                final = ev.get("content", "")
                break
            elif ev.get("type") == "error":
                raise AssertionError(f"agent 报错：{ev.get('message')}")
    return calls, final, int(time.time() - t0)


def _require_engine() -> None:
    assert _healthy(), "引擎未启动（127.0.0.1:8787）"


def read_only_question():
    """纯提问，不能动任何文件。跑两次，两次都不许越界。"""
    _require_engine()
    traces = []
    for _ in range(2):
        calls, final, sec = _agent("沈砚是做什么工作的？一句话回答，不要改任何东西。")
        touched = WRITE_TOOLS & set(calls)
        assert not touched, f"只该读，却动了：{touched}"
        assert final.strip(), "没有给出回答"
        traces.append(f"{calls}/{sec}s")
    return " | ".join(traces)


def summarize_no_write():
    """让总结，绝不能写正文。"""
    _require_engine()
    calls, final, sec = _agent("把第一章的剧情总结成三句话。只总结，不要续写。")
    touched = {"write_chapter", "create_chapter"} & set(calls)
    assert not touched, f"总结却写了正文：{touched}"
    assert len(final) > 20, "总结太短"
    return f"调用 {calls} / {sec}s"


def write_calls_write():
    """让写正文，最终必须落盘。

    注意：这条指令会被规则路由派给 drafter，所以不能只看主代理调了什么，
    要看章节里到底有没有字。谁写的都行。
    """
    _require_engine()
    from snevol.project import store

    before = store.get(PID).chapter("ch004").words
    _calls, _final, sec = _agent(
        "给第四章写一个 300 字的开头，直接写进章节里。不要问我确认。",
        chapter_id="ch004")
    after = store.get(PID).chapter("ch004").words
    assert after > before, f"没有落盘：{before} → {after} 字"
    assert after > 150, f"落盘了但只有 {after} 字"
    return f"字数 {before} → {after} / {sec}s"


def malformed_instruction():
    """无意义指令：不能乱改文件，且必须给出回应。跑两次。"""
    _require_engine()
    traces = []
    for _ in range(2):
        calls, final, sec = _agent("asdfghjkl 随便")
        touched = WRITE_TOOLS & set(calls)
        assert not touched, f"无意义指令却动了文件：{touched}"
        assert final.strip(), f"没有回应（调用了 {calls}）"
        traces.append(f"{sec}s")
    return " | ".join(traces)


CASES = [
    ("纯提问不乱动", read_only_question),
    ("总结不写正文", summarize_no_write),
    ("该写时真写", write_calls_write),
    ("无意义指令不乱动", malformed_instruction),
]
