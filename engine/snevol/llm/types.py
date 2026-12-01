"""LLM 层的公共类型：请求、消息、统一事件流。

事件流只有五种，所有厂商适配器最终都产出这五种之一，
上层（agents / api）不允许出现厂商分支。
"""

from __future__ import annotations

from enum import StrEnum
from typing import Any, Literal

from pydantic import BaseModel, Field


class Role(StrEnum):
    SYSTEM = "system"
    USER = "user"
    ASSISTANT = "assistant"


class Message(BaseModel):
    role: Role
    content: str

    @classmethod
    def system(cls, text: str) -> "Message":
        return cls(role=Role.SYSTEM, content=text)

    @classmethod
    def user(cls, text: str) -> "Message":
        return cls(role=Role.USER, content=text)

    @classmethod
    def assistant(cls, text: str) -> "Message":
        return cls(role=Role.ASSISTANT, content=text)


class CompletionRequest(BaseModel):
    """一次补全请求。不指定具体模型，由 router 按能力选。"""

    messages: list[Message]
    task: str = "general"                       # 语义标签：chapter.draft / blueprint ...
    caps: list[str] = Field(default_factory=list)  # 能力要求：long_form / json / planning
    system: str | None = None                   # 协议层负责放到正确位置
    json_mode: bool = False
    temperature: float | None = None
    max_tokens: int | None = None
    tokens_hint: int = 0                        # 预估输入量，用于上下文窗口筛选
    model: str | None = None                    # 显式指定（"provider/model"）则跳过路由
    provider: str | None = None
    stop: list[str] | None = None
    # 推理档位。空 = 不传，走厂商默认。
    # "minimal" 用来压记账类任务（抽摘要/事实/状态）的思维链 —— 这些活儿是照着
    # 正文抄，想得越久越浪费，而且推理 token 和正文共用 max_tokens。
    reasoning_effort: str = ""

    # 传了 project_id 就由引擎分层装配上下文，messages 只放用户指令。
    # 这是防止长篇爆上下文与幻觉漂移的关键：模型永远看不到全文。
    project_id: str = ""
    chapter_id: str = ""
    selection: str = ""

    meta: dict[str, Any] = Field(default_factory=dict)


class Usage(BaseModel):
    input_tokens: int = 0
    output_tokens: int = 0
    cached_tokens: int = 0
    cost_usd: float = 0.0


class StreamEvent(BaseModel):
    """统一事件。SSE 序列化为 data: {json}\\n\\n"""

    type: Literal["delta", "reasoning", "usage", "done", "error"]
    text: str = ""
    usage: Usage | None = None
    finish: str = ""
    code: str = ""
    message: str = ""
    retryable: bool = False
    provider: str = ""
    model: str = ""
    # 本次调用的 run id：前端拿它去查这一轮的积分消耗（积分结算是后台异步的）
    run_id: int = 0

    def to_sse(self) -> str:
        payload = self.model_dump(exclude_none=True, exclude_defaults=True)
        import json

        return f"data: {json.dumps(payload, ensure_ascii=False)}\n\n"


class LLMError(Exception):
    """带结构化信息的调用失败，便于上层决定是否降级。"""

    def __init__(self, message: str, *, code: str = "unknown", retryable: bool = False,
                 status: int | None = None, provider: str = "", model: str = "") -> None:
        super().__init__(message)
        self.code = code
        self.retryable = retryable
        self.status = status
        self.provider = provider
        self.model = model

    def to_event(self) -> StreamEvent:
        return StreamEvent(type="error", code=self.code, message=str(self),
                           retryable=self.retryable, provider=self.provider,
                           model=self.model)
