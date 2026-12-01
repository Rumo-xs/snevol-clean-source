"""<NICKNAME>这个人：她的状态住在引擎里，不由前端反推。

**为什么要有这个模块**
之前她是"从界面状态猜出来的"：客户端看到 `agentRunning` 就当她看稿，
看到回复超过 400 字就当她满足。那是把人格建在 UI 副作用上 ——
换个前端、改个阈值，人就变了。而且 agent 自己不知道自己此刻是什么样子，
只能靠 `pet_act` 临时喊一句。

现在反过来：引擎持有她的状态（情绪、亲密度、上一句话、最近做过什么），
agent 每走一步都会推动她，并且**能读到自己的状态**（写进系统提示的动态一行）。
前端只负责按这个状态画。

一句话：她不是界面的装饰，是引擎里的一个人。
"""

from __future__ import annotations

import json
import re
import threading
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any
from . import textio

_LOCK = threading.Lock()
_state: "CharacterState | None" = None

# 情绪 → 给模型看的一句话（让它"知道自己现在什么脸色"）
MOOD_ZH = {
    "calm": "平静",
    "happy": "高兴",
    "content": "满足，刚陪他干完一段活",
    "reading": "正看着稿子，专注",
    "sleepy": "有点困，安静着",
    "sad": "蔫了，被泼了冷水",
    "panic": "慌，怕事情搞砸",
    "glance": "想开口又忍着",
}

# 写工具 → 她这一轮"算干了活"
_WRITE_HINTS = {"write", "dangerous"}


def _home() -> Path:
    import os

    root = os.environ.get("SNEVOL_HOME")
    if root:
        return Path(root)
    return Path.home() / ".snevol"


def _path() -> Path:
    return _home() / "character.json"


@dataclass
class CharacterState:
    mood: str = "calm"
    affinity: int = 40
    last_line: str = ""
    last_action: str = ""
    notes: list[str] = field(default_factory=list)   # 最近说过的几句，滚动保留
    did_work: bool = False
    updated: float = 0.0

    # ----------------------------------------------------------------  exporters

    def snapshot(self) -> dict[str, Any]:
        return asdict(self)

    def brief(self) -> str:
        """写进系统提示的一句话：让她知道自己此刻的样子。"""
        bits = [f"你此刻：{MOOD_ZH.get(self.mood, '平静')}"]
        if self.affinity >= 70:
            bits.append("和他很熟了，说话可以随意")
        elif self.affinity < 30:
            bits.append("刚认识不久，别太熟络")
        if self.last_line:
            bits.append(f"上一句你说的是「{self.last_line}」")
        # 再往前那几句也带上：她会记得自己刚才说过什么，而不是每轮重新做人
        earlier = [n for n in self.notes[-4:] if n != self.last_line][-2:]
        if earlier:
            bits.append(f"之前你说过：{'；'.join(earlier)}")
        return "。".join(bits) + "。"

    # ----------------------------------------------------------------  状态推进

    # 这一轮她**明确指定**过的表情。on_final 不许覆盖 —— 那是她自己的声明。
    _explicit: str = ""

    def begin_run(self) -> None:
        """开始一轮：她凑过来看稿。"""
        self.mood = "reading"
        self.did_work = False
        self._explicit = ""
        self.updated = time.time()

    def on_tool(self, name: str, risk: str) -> None:
        """调了一个工具。写操作会让她"有成就感"，读操作只让她继续看着。"""
        self.last_action = name
        if risk in _WRITE_HINTS:
            self.did_work = True
            self.mood = "content"
            self.affinity = min(100, self.affinity + 1)
        elif self.mood == "calm":
            self.mood = "reading"
        self.updated = time.time()

    def on_final(self, text: str, stopped: str = "") -> None:
        """一轮结束。她的话就是她说的最后一句。"""
        line = last_sentence(text)
        # 注意：last_sentence 是按 ？切句的，切完尾部已经没有问号了。
        # 要判断"她是不是在反问"，得看**原文**结尾，不是看摘出来的那一句。
        asks = text.strip().endswith(("？", "?"))
        if self._explicit:
            # 她这一轮自己说过"我现在是什么状态"，就以她为准
            self.mood = self._explicit
        elif stopped:
            self.mood = "sad"
        elif asks:
            # 反问你 = 她有点不确定，别装满足
            self.mood = "glance"
        elif self.did_work:
            self.mood = "content"
        else:
            self.mood = "calm"
        if line:
            self.last_line = line
            self.notes = (self.notes + [line])[-5:]
        if self.mood == "content":
            self.affinity = min(100, self.affinity + 2)
        self.updated = time.time()

    def on_error(self) -> None:
        self.mood = "panic"
        self.affinity = max(0, self.affinity - 1)
        self.updated = time.time()

    def set_mood(self, mood: str) -> bool:
        """给 agent 用的：她想明确表达某种状态时直接改。"""
        if mood not in MOOD_ZH:
            return False
        self.mood = mood
        self._explicit = mood
        self.updated = time.time()
        return True


def last_sentence(text: str) -> str:
    """取最后一句人话，清掉 markdown。超过 30 字返回空（不塞半句）。"""
    t = re.sub(r"[*_`#>]", "", text or "")
    t = re.sub(r"^\s*[-·•]\s*", "", t, flags=re.M)
    parts = [p.strip() for p in re.split(r"[。！？!?\n]", t) if p.strip()]
    if not parts:
        return ""
    last = parts[-1]
    return last if len(last) <= 30 else ""


# ----------------------------------------------------------------  持久化


def _load() -> CharacterState:
    try:
        raw = textio.read_json(_path())
        return CharacterState(**{k: v for k, v in raw.items()
                                 if k in CharacterState.__dataclass_fields__})
    except Exception:
        return CharacterState()


def get() -> CharacterState:
    """单例。进程内共享，落盘只为重启后她还记得上次的事。"""
    global _state
    with _LOCK:
        if _state is None:
            _state = _load()
        return _state


def save() -> None:
    with _LOCK:
        if _state is None:
            return
        try:
            _path().parent.mkdir(parents=True, exist_ok=True)
            _path().write_text(
                json.dumps(_state.snapshot(), ensure_ascii=False, indent=1),
                encoding="utf-8",
            )
        except Exception:
            # 她的状态存不下不是致命错误，别把一轮运行搞挂
            pass


def reset_for_test() -> None:
    global _state
    with _LOCK:
        _state = None
