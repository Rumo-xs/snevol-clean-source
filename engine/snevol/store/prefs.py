"""模型级偏好：上下文档位与推理强度。

为什么存在引擎而不是前端内存：这两项会影响真实请求（token 上限、reasoning_effort），
重启客户端之后必须还在，而且以后别的入口（流水线、CLI）也要按同一份偏好走。

不写进 providers/*.json：那是「这家厂商怎么接」的声明，不该混进「我这次想用多大力气」。
"""

from __future__ import annotations

import json
import os
import threading
from typing import Literal

from pydantic import BaseModel, Field

from ..paths import HOME_DIR, ensure_dirs
from .. import textio

PREFS_PATH = HOME_DIR / "preferences.json"

# 档位 → 单次运行的 token 上限。取窗口的一半：留一半给输出与工具往返。
# 单轮 token 上限。0 = 不限制。
# 之前是 300k 档 15 万、1M 档 50 万 —— 长任务（整本通读、多章连写）会被硬掐断，
# 而掐断时已经花掉的 token 一分不退，反而更浪费。
# 现在默认不限；真要设，改这里或让调用方传 token_budget。
CTX_BUDGET = {"300k": 0, "1m": 0}

# 档位就是「模型窗口」：圆饼的分母用它，而不是 providers 里可能过期的 ctx_in
CTX_WINDOW = {"300k": 300_000, "1m": 1_000_000}

CtxTier = Literal["300k", "1m"]
Effort = Literal["", "low", "medium", "high"]

_LOCK = threading.RLock()


class ModelPref(BaseModel):
    ctx: CtxTier = "300k"
    effort: Effort = ""


class Prefs(BaseModel):
    version: int = 1
    models: dict[str, ModelPref] = Field(default_factory=dict)
    # 子代理单独指定模型：{"drafter": "anthropic/claude-..."}。
    # 正文写作最吃模型能力，通常希望它比主代理更强，而不是跟着主代理将就。
    agents: dict[str, str] = Field(default_factory=dict)


def load() -> Prefs:
    try:
        if PREFS_PATH.exists():
            return Prefs.model_validate_json(textio.read_text(PREFS_PATH))
    except Exception:  # noqa: BLE001 - 偏好坏了不该拖垮启动
        pass
    return Prefs()


def _save(prefs: Prefs) -> None:
    ensure_dirs()
    tmp = PREFS_PATH.with_suffix(".json.tmp")
    tmp.write_text(prefs.model_dump_json(indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, PREFS_PATH)


def set_model(ref: str, ctx: str | None = None, effort: str | None = None) -> Prefs:
    ref = (ref or "").strip()
    if not ref:
        raise ValueError("模型引用为空")
    with _LOCK:
        prefs = load()
        cur = prefs.models.get(ref, ModelPref())
        data = cur.model_dump()
        if ctx is not None:
            data["ctx"] = ctx
        if effort is not None:
            data["effort"] = effort
        prefs.models[ref] = ModelPref.model_validate(data)
        _save(prefs)
        return prefs


def set_agent_model(agent_id: str, ref: str) -> Prefs:
    agent_id = (agent_id or "").strip()
    if not agent_id:
        raise ValueError("子代理 id 为空")
    with _LOCK:
        prefs = load()
        ref = (ref or "").strip()
        if ref:
            prefs.agents[agent_id] = ref
        else:
            prefs.agents.pop(agent_id, None)
        _save(prefs)
        return prefs


def agent_model(agent_id: str) -> str:
    return (load().agents.get(agent_id) or "").strip()


def window_for(ref: str, fallback: int = 0) -> int:
    """有效窗口 = min(档位, 模型自身上限)。

    档位是用户声明的"我愿意用多大"，模型配置是"它真能装多少"。
    取小的那个：1M 档配 200k 模型不会冒充 1M，1M 模型也不会被 300k 档压死。
    """
    prefs = load()
    if ref not in prefs.models:
        # 没设过档位：直接给模型真实窗口，别用 300k 把 1M 的模型压成小窗
        return fallback if fallback and fallback > 0 else 300_000
    tier_win = CTX_WINDOW.get(prefs.models[ref].ctx or "300k", 300_000)
    if fallback and fallback > 0:
        return min(tier_win, fallback)
    return tier_win


def get_model(ref: str) -> ModelPref:
    return load().models.get(ref, ModelPref())


def effort_for(ref: str) -> str:
    return get_model(ref).effort


def budget_for(ref: str) -> int:
    return CTX_BUDGET.get(get_model(ref).ctx, 0)


def to_dict() -> dict:
    data = load().model_dump()
    data["ctx_budget"] = CTX_BUDGET
    return data


def json_text() -> str:
    return json.dumps(to_dict(), ensure_ascii=False)
