"""JetHub 宿主的 RPC 客户端。

宿主只开了一个入口：`POST /api/jet-hub`，信封形如
`{type:'client-request', rpcId, method:'jet-hub', payload:{method, payload}}`，
应答 `{type:'server-response', rpcId, result:{ok:true, value} | {ok:false, error}}`。
rpcId 必须唯一 —— 宿主按 id 对号回包。

约定：这个模块**只搬运**，不做业务判断；也不把任何凭据往上层抛
（`gateway.getEnabled` 与 `backup.export` 都带明文密钥，由路由层决定怎么遮）。
"""

from __future__ import annotations

import os
import time
from typing import Any

import httpx


class JethubError(RuntimeError):
    """宿主明确的失败（ok:false）或连不上。"""

    def __init__(self, message: str, code: str = "rpc") -> None:
        super().__init__(message)
        self.code = code


_clients: dict[int, tuple[Any, httpx.AsyncClient]] = {}

# 只读方法的短缓存：页面一次刷新会连着问 order/status/gateway/backup 好几遍，
# 3 秒内复用同一份，避免自己打自己。
_TTL_SEC = 3.0
_cache: dict[str, tuple[float, Any]] = {}


def _endpoint() -> str:
    from .jethub_sidecar import RPC_PORT

    return f"http://127.0.0.1:{RPC_PORT}/api/jet-hub"


def _shared() -> httpx.AsyncClient:
    """按事件循环分池复用连接。

    ⚠️ 两个坑，都在这里：
    1. **必须按 loop 分**：积分结算跑在后台线程里（`credits.settle_async`），
       它用 `asyncio.run` 起自己的 loop；复用主 loop 创建的 client，
       第一个 await 就会炸 `Event loop is closed` —— 记账会静默失败。
    2. **不能只按 id(loop) 记**：loop 对象销毁后 `id()` 会被下一个 loop 复用，
       于是新 loop 拿到的是挂死在旧 loop 上的 client，报「宿主未响应」。
       所以存 (loop, client) 并校验同一个对象。
    """
    import asyncio

    loop = asyncio.get_running_loop()
    key = id(loop)
    entry = _clients.get(key)
    if entry is not None and entry[0] is loop and not entry[1].is_closed:
        return entry[1]
    client = httpx.AsyncClient(
        timeout=httpx.Timeout(30.0),
        limits=httpx.Limits(max_connections=8, max_keepalive_connections=8,
                            keepalive_expiry=60.0),
    )
    _clients[key] = (loop, client)
    return client


async def aclose() -> None:
    import asyncio

    entry = _clients.pop(id(asyncio.get_running_loop()), None)
    if entry is not None and not entry[1].is_closed:
        await entry[1].aclose()


async def call(method: str, payload: dict[str, Any] | None = None, timeout: float = 25.0) -> Any:
    """发一次 RPC，返回 result.value。失败抛 JethubError。"""
    body = {
        "type": "client-request",
        "rpcId": f"engine-{os.getpid()}-{time.time_ns()}",
        "method": "jet-hub",
        "payload": {"method": method, "payload": payload or {}},
    }
    try:
        resp = await _shared().post(_endpoint(), json=body, timeout=timeout)
        doc = resp.json()
    except httpx.HTTPError as exc:
        raise JethubError(f"JetHub 宿主未响应：{exc}", code="offline") from exc
    except ValueError as exc:
        raise JethubError("JetHub 宿主返回的不是 JSON", code="protocol") from exc

    result = doc.get("result") if isinstance(doc, dict) else None
    if not isinstance(result, dict):
        raise JethubError("响应格式异常：缺少 result", code="protocol")
    if not result.get("ok"):
        err = result.get("error") or {}
        raise JethubError(str(err.get("message") or err.get("code") or "未知错误"),
                          code=str(err.get("code") or "rpc"))
    return result.get("value")


def cache_key(method: str, payload: dict[str, Any] | None) -> str:
    return f"{method}|{sorted((payload or {}).items())}"


async def call_cached(method: str, payload: dict[str, Any] | None = None,
                      ttl: float = _TTL_SEC, timeout: float = 25.0) -> Any:
    """只读方法的短缓存版。写操作（签到/登录）不要用它。"""
    key = cache_key(method, payload)
    hit = _cache.get(key)
    now = time.monotonic()
    if hit is not None and now - hit[0] < ttl:
        return hit[1]
    value = await call(method, payload, timeout)
    _cache[key] = (now, value)
    return value


def drop_cache(prefix: str = "") -> None:
    """改完状态后清缓存（签到/登录/导出之后调用）。"""
    for key in [k for k in _cache if k.startswith(prefix)]:
        _cache.pop(key, None)


async def call_safe(method: str, payload: dict[str, Any] | None = None,
                    timeout: float = 25.0) -> Any:
    """失败返回 None 的旁路读取：汇总页里某一路失败不该整页报错。"""
    try:
        return await call(method, payload, timeout)
    except JethubError:
        return None


def mask_key(key: str) -> str:
    """密钥只露首尾各 4 位。空值原样返回空字符串。"""
    key = (key or "").strip()
    if len(key) <= 10:
        return "已配置" if key else ""
    return f"{key[:4]}…{key[-4:]}"
