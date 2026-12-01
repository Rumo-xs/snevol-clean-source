"""厂商直连适配器的公共骨架：错误分类、SSE 解析、连接复用。

设计约定（很重要）：
- 适配器**只负责"怎么跟这家说话"**：鉴权头、请求体归一化、把 SSE 拆成事件。
- 路由、记账、降级都由上层 `llm/router` 决定，适配器不自己重试。
- 凭据由 `creds` 提供，适配器不写回凭据；需要刷新时抛 `session_dead`，
  由用户重新在 JetHub 登录（刷新逻辑在 JetHub，不在这里重复实现一遍）。
"""

from __future__ import annotations

import json
from abc import ABC, abstractmethod
from collections.abc import AsyncIterator
from typing import Any

import httpx

# 错误分类沿用 dsh-workbuddy-connect 的口径（它在真上游上跑过），
# 这样上层能区分"额度没了"（别降级）和"临时失败"（可以换一家）。
CREDIT_MARKERS = (
    "insufficient credit", "no credit", "credit exhausted", "out of credit",
    "quota exceeded", "quota exhaust", "payment required", "credit not enough",
    "积分不足", "额度不足", "余额不足", "积分用完", "额度用尽", "没有积分",
)
SESSION_MARKERS = ("Offline user session not found", "12153", "unapproved channel", "11128")


class VendorError(RuntimeError):
    def __init__(self, message: str, *, kind: str = "client", status: int = 0,
                 vendor: str = "") -> None:
        super().__init__(message)
        self.kind = kind
        self.status = status
        self.vendor = vendor

    @property
    def retryable(self) -> bool:
        return self.kind in ("rate", "server", "transport")


def classify(status: int, body: str) -> str:
    if status == 402:
        return "hard_credit"
    lowered = body.lower()
    for marker in CREDIT_MARKERS:
        if marker.lower() in lowered or marker in body:
            return "hard_credit"
    for marker in SESSION_MARKERS:
        if marker in body:
            return "session_dead"
    if status == 429:
        return "rate"
    if status == 404:
        return "not_found"
    if status >= 500:
        return "server"
    return "client"


_clients: dict[int, httpx.AsyncClient] = {}


def client() -> httpx.AsyncClient:
    """按事件循环复用连接池。

    本机实测：新建连接 ≈250ms，同连接后续请求 2–8ms；厂商都在公网上，
    TLS 握手更贵，所以绝不 per-request new client。

    但要**按 loop 分池**：httpx.AsyncClient 绑在创建它的 loop 上，
    脚本里连续两次 `asyncio.run(...)` 复用同一个 client 会报
    "Event loop is closed"（实测踩到）。引擎里只有一个 uvicorn loop，
    所以这里的分池对线上没有额外开销。
    """
    import asyncio

    key = id(asyncio.get_running_loop())
    cached = _clients.get(key)
    if cached is None or cached.is_closed:
        cached = httpx.AsyncClient(
            timeout=httpx.Timeout(connect=15.0, read=300.0, write=60.0, pool=15.0),
            limits=httpx.Limits(max_connections=12, max_keepalive_connections=12,
                                keepalive_expiry=120.0),
            follow_redirects=True,
        )
        _clients[key] = cached
    return cached


async def sse_events(resp: httpx.Response) -> AsyncIterator[dict[str, Any]]:
    """把 `data: {...}` 逐行拆成 JSON 对象。`[DONE]` 直接结束。"""
    async for line in resp.aiter_lines():
        if not line or not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if data == "[DONE]":
            return
        try:
            chunk = json.loads(data)
        except json.JSONDecodeError:
            continue
        if isinstance(chunk, dict):
            yield chunk


class VendorAdapter(ABC):
    """一家厂商。实现两件事：拉模型目录、发一次流式对话。"""

    id: str = ""
    label: str = ""

    @abstractmethod
    async def models(self, cred) -> list[dict[str, Any]]:
        """返回 [{id,label,ctx_in,ctx_out,caps,price,quality}]，字段对齐 ModelSpec。"""

    @abstractmethod
    def stream(self, cred, model: str, messages: list[dict[str, Any]], **opts) -> AsyncIterator[dict[str, Any]]:
        """产出 {"type":"delta"|"reasoning"|"usage"|"done", ...}。"""

    async def probe(self, cred, model: str) -> dict[str, Any]:
        """最小可用性验证：真发一条，拿首字。"""
        import time

        started = time.perf_counter()
        got = ""
        try:
            async for ev in self.stream(cred, model, [{"role": "user", "content": "ping"}]):
                if ev.get("type") in ("delta", "reasoning") and ev.get("text"):
                    got = ev["text"][:20]
                    break
        except VendorError as exc:
            return {"ok": False, "code": exc.kind, "message": str(exc)[:300]}
        except Exception as exc:  # noqa: BLE001 - 探测不该把异常抛给界面
            return {"ok": False, "code": "error", "message": str(exc)[:300]}
        return {"ok": True, "latency_ms": int((time.perf_counter() - started) * 1000),
                "sample": got}
