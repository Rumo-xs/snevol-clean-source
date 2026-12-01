"""项目会话：同一本书的对话要留得住。

之前每一轮都是独立的：新的指令一来，上一轮的步骤和结论就被前端清空，模型那边也
看不到前面说过什么。结果是「继续」「按刚才说的」这类话全部失效，同一个项目里
问第二遍还得重述背景。

这里做两件事：
  1. 落盘：<项目>/chat/session.json，跟着书走，重开项目还在；
  2. 回灌：把最近几轮压成 user/assistant 消息放进 Agent 的 messages。

刻意**不存工具调用协议结构**：历史里的 tool_calls 需要完整回放才合法，一旦中间
某轮的参数被裁掉，回放就会让模型看到半截 JSON。所以只存「用户说了什么 + 最终答了什么」，
工具步骤单独存一份给界面看。模型需要细节时会自己再查一次。
"""

from __future__ import annotations

import json
import os
import threading
import time
from typing import Any

from pydantic import BaseModel, Field

from .. import textio
from .store import PROJECTS_DIR

MAX_TURNS = 200
MAX_STEPS = 80
# 会话里每一步的 detail 原样存，不再截断。
# 一个工具结果就是一本书里的一段文字，磁盘上几 MB 的事；
# 截断反而让"点开看详情"永远看不全。
STEP_PREVIEW = 0
HISTORY_TURNS = 6
HISTORY_ANSWER = 1200
HISTORY_INSTRUCTION = 600
HISTORY_TOTAL = 6000

_LOCK = threading.RLock()


class ChatStep(BaseModel):
    """一步操作，只保留界面要显示的信息。"""

    type: str = ""
    name: str = ""
    label: str = ""
    detail: str = ""
    # 这一步碰了多少字（读/写正文）。界面用它显示「已写入 2,431 字」，
    # 而不是把整段正文糊进会话。
    chars: int = 0
    ok: bool = True


class ChatTurn(BaseModel):
    id: str = ""
    ts: float = 0.0
    instruction: str = ""
    answer: str = ""
    error: str = ""
    # 因预算 / 无进展 / 步数保险丝停下时记原因；正常结束为空
    stop: str = ""
    model: str = ""
    # 这一轮真实跑了几步（引擎的循环计数）。steps 是事件摘要，一条事件不等于一步。
    step_count: int = 0
    # 这一轮的实际开销（前端悬停时显示）。0 = 旧数据，界面上就不显示
    elapsed_ms: int = 0
    input_tokens: int = 0
    output_tokens: int = 0
    cached_tokens: int = 0
    # 这一轮在用量表里的 run id：积分账单靠它回查（0 = 老数据/没记）
    run_id: int = 0
    # 这一轮消耗的积分；None = 不计积分（非积分制厂商）或还没结算完
    credits_used: float | None = None
    steps: list[ChatStep] = Field(default_factory=list)

    @property
    def done(self) -> bool:
        return bool(self.answer or self.error)


class ChatFile(BaseModel):
    version: int = 1
    updated: float = 0.0
    turns: list[ChatTurn] = Field(default_factory=list)


def _root(pid: str):
    return PROJECTS_DIR / pid / "chat"


def _path(pid: str):
    return _root(pid) / "session.json"


def load(pid: str) -> ChatFile:
    path = _path(pid)
    if not path.exists():
        return ChatFile()
    try:
        return ChatFile.model_validate_json(textio.read_text(path))
    except Exception:  # noqa: BLE001 - 会话坏了不能拖垮写作
        # 但不能**静默**当空：下一轮 append 会把这个文件整个覆盖掉，
        # 用户几十轮的对话就这么没了，而且没有任何痕迹。
        # 挪到旁边留证（只留最近 3 份，避免坏文件无限堆积）。
        _quarantine(path)
        return ChatFile()


def _quarantine(path) -> None:
    try:
        stamp = time.strftime("%Y%m%d-%H%M%S")
        target = path.with_name(f"session.json.corrupt-{stamp}")
        path.replace(target)
        olds = sorted(path.parent.glob("session.json.corrupt-*"))
        for old in olds[:-3]:
            old.unlink(missing_ok=True)
    except OSError:
        pass


def _save(pid: str, data: ChatFile) -> None:
    root = _root(pid)
    root.mkdir(parents=True, exist_ok=True)
    data.updated = time.time()
    tmp = root / "session.json.tmp"
    tmp.write_text(data.model_dump_json(indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, _path(pid))


def append(pid: str, instruction: str, answer: str = "", error: str = "",
           steps: list[dict[str, Any]] | None = None, model: str = "",
           stop: str = "", step_count: int = 0, elapsed_ms: int = 0,
           input_tokens: int = 0, output_tokens: int = 0,
           cached_tokens: int = 0, run_id: int = 0) -> ChatTurn:
    turn = ChatTurn(
        id=f"t{int(time.time() * 1000)}",
        ts=time.time(),
        instruction=instruction.strip()[:4000],
        answer=answer.strip(),
        error=error.strip()[:1000],
        stop=stop.strip()[:200],
        model=model,
        steps=[_digest(s) for s in (steps or [])][:MAX_STEPS],
        step_count=max(0, int(step_count or 0)),
        elapsed_ms=max(0, int(elapsed_ms or 0)),
        input_tokens=max(0, int(input_tokens or 0)),
        output_tokens=max(0, int(output_tokens or 0)),
        cached_tokens=max(0, int(cached_tokens or 0)),
        run_id=max(0, int(run_id or 0)),
    )
    with _LOCK:
        data = load(pid)
        data.turns.append(turn)
        if len(data.turns) > MAX_TURNS:
            data.turns = data.turns[-MAX_TURNS:]
        _save(pid, data)
    return turn


def _digest(step: dict[str, Any]) -> ChatStep:
    detail = str(step.get("detail") or "")
    if STEP_PREVIEW and len(detail) > STEP_PREVIEW:
        detail = detail[:STEP_PREVIEW] + "…"
    return ChatStep(
        type=str(step.get("type") or "")[:32],
        name=str(step.get("name") or "")[:64],
        label=str(step.get("label") or "")[:40],
        detail=detail,
        ok=bool(step.get("ok", True)),
    )


def delete_turn(pid: str, turn_id: str) -> bool:
    """删掉一轮。返回是否真的删了。"""
    with _LOCK:
        data = load(pid)
        keep = [t for t in data.turns if t.id != turn_id]
        if len(keep) == len(data.turns):
            return False
        data.turns = keep
        _save(pid, data)
        return True


def clear(pid: str) -> None:
    with _LOCK:
        path = _path(pid)
        try:
            path.unlink()
        except OSError:
            pass


def to_dict(pid: str) -> dict[str, Any]:
    data = load(pid)
    # 积分结算是后台异步的，落会话时通常还没算完；这里读的时候补上，
    # 于是「重开客户端也能看到上一轮花了多少积分」。
    for turn in data.turns:
        if turn.run_id and turn.credits_used is None:
            try:
                from ..store import db as _db
                entry = _db.run_credits(turn.run_id)
                if entry is not None:
                    turn.credits_used = round(float(entry["used"]), 2)
            except Exception:  # noqa: BLE001 - 补账失败不该影响会话读取
                pass
    return {
        "version": data.version,
        "updated": data.updated,
        "turns": [t.model_dump() for t in data.turns],
    }


def prompt_history(pid: str, *, max_turns: int = HISTORY_TURNS,
                   max_chars: int = HISTORY_TOTAL) -> list[dict[str, str]]:
    """最近几轮压成 user / assistant 消息，供模型参考。

    只取「有结论」的轮次：失败的轮次灌进去只会让模型学到一条死路。
    预算从最新往回算，宁可少给几轮，也不要让历史挤掉本章的上下文。
    """
    data = load(pid)
    picked: list[ChatTurn] = []
    used = 0
    for turn in reversed(data.turns):
        if not turn.answer.strip():
            continue
        cost = min(len(turn.answer), HISTORY_ANSWER) + min(len(turn.instruction), HISTORY_INSTRUCTION)
        if used + cost > max_chars or len(picked) >= max_turns:
            break
        picked.append(turn)
        used += cost
    picked.reverse()

    out: list[dict[str, str]] = []
    for turn in picked:
        ins = turn.instruction.strip()
        ans = turn.answer.strip()
        if not ins:
            continue
        out.append({"role": "user", "content": ins[:HISTORY_INSTRUCTION]})
        out.append({"role": "assistant", "content": ans[:HISTORY_ANSWER]})
    return out


def summary_for_prompt(pid: str) -> str:
    """给 system 用的一行提示，告诉模型历史存在、该怎么用。"""
    n = len(load(pid).turns)
    if n == 0:
        return ""
    return (f"【本项目此前已有 {n} 轮对话】下面是最近的几轮。"
            "用户的「继续 / 按刚才说的 / 就那样改」指的是这些内容；"
            "需要细节时重新查项目文件，不要凭记忆编造。")


def _json(pid: str) -> str:
    return json.dumps(to_dict(pid), ensure_ascii=False)
