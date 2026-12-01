"""后台任务池：同一件事同一时刻只跑一份。

为什么需要这一层：
保存一章会顺手触发「记忆回落」（抽梗概 / 事实 / 角色状态）。原来是
`asyncio.create_task(...)` 直接甩出去，一次保存一个任务，没有任何登记。后果：

1. **叠加**：用户连按三次保存 = 三个回落任务同时打模型，各自读到不同版本的正文，
   最后谁最后写谁赢 —— 前面两次的 token 白烧，结果还可能更旧。
2. **失控**：写 30 章时后台同时开着 30 路 LLM，网关直接 429。
3. **静默失败**：没人 await 的任务异常只会打到 stderr（`Task exception was never
   retrieved`），界面上看不到，用户以为回落成功了。

这里给三样东西：按 key 去重（同一个 key 后来的取代先来的）、全局限流、
异常统一记账。任务本身仍然不阻塞调用方 —— 保存不该等回落。
"""

from __future__ import annotations

import asyncio
import logging
import time
from collections.abc import Awaitable, Callable
from typing import Any

log = logging.getLogger("snevol.jobs")

# 同时最多跑几个回落。回落是「打模型」，不是 CPU 活：并发太高只会一起变慢，
# 还会把上游打到 429。串行一点反而更快出结果。
MAX_CONCURRENT = 2

_tasks: dict[str, asyncio.Task[Any]] = {}
_started: dict[str, float] = {}
_errors: dict[str, str] = {}
_sem: asyncio.Semaphore | None = None
_sem_loop: asyncio.AbstractEventLoop | None = None


def _semaphore() -> asyncio.Semaphore:
    """信号量必须绑在当前事件循环上。

    引擎只有一条循环，但测试里每个 asyncio.run 都是一条新循环；
    复用旧循环的 Semaphore 会抛「attached to a different loop」。
    """
    global _sem, _sem_loop
    loop = asyncio.get_running_loop()
    if _sem is None or _sem_loop is not loop:
        _sem = asyncio.Semaphore(MAX_CONCURRENT)
        _sem_loop = loop
    return _sem


def submit(key: str, factory: Callable[[], Awaitable[Any]], *,
           replace: bool = True) -> bool:
    """登记一个后台任务。

    key 相同且还在跑时：`replace=True` 取消旧任务再起新的（最新一次保存说了算），
    `replace=False` 直接跳过（同一份输入重复触发没有意义）。

    返回是否真的起了新任务。没有运行中的事件循环时返回 False —— 后台增强项
    不该让主流程（保存）失败。
    """
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        log.debug("没有运行中的事件循环，跳过后台任务 %s", key)
        return False

    old = _tasks.get(key)
    if old is not None and not old.done():
        if not replace:
            return False
        old.cancel()

    async def runner() -> Any:
        try:
            async with _semaphore():
                return await factory()
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # noqa: BLE001 - 后台任务失败必须留痕，不能冒到循环
            _errors[key] = f"{type(exc).__name__}: {exc}"[:300]
            log.warning("后台任务失败 %s: %s", key, exc)
            return None

    task = loop.create_task(runner(), name=f"job:{key}")
    _tasks[key] = task
    _started[key] = time.time()

    def _done(t: asyncio.Task[Any]) -> None:
        if _tasks.get(key) is t:
            _tasks.pop(key, None)
        if not t.cancelled() and t.exception() is None:
            _errors.pop(key, None)

    task.add_done_callback(_done)
    return True


def running(key: str) -> bool:
    t = _tasks.get(key)
    return t is not None and not t.done()


def stats() -> dict[str, Any]:
    """给体检接口看：现在有几个后台活在跑、跑了多久、最近错在哪。"""
    now = time.time()
    items = []
    for key, task in list(_tasks.items()):
        if task.done():
            continue
        items.append({
            "key": key,
            "seconds": round(now - _started.get(key, now), 1),
        })
    return {
        "inflight": len(items),
        "limit": MAX_CONCURRENT,
        "jobs": sorted(items, key=lambda x: -x["seconds"]),
        "errors": dict(_errors),
    }


async def drain(timeout: float = 0.0) -> None:
    """等后台任务收尾。给测试用：断言之前先让回落跑完，避免用例之间互相干扰。"""
    pending = [t for t in list(_tasks.values()) if not t.done()]
    if not pending:
        return
    if timeout > 0:
        await asyncio.wait(pending, timeout=timeout)
    else:
        await asyncio.gather(*pending, return_exceptions=True)


def reset() -> None:
    """测试隔离用：把登记表清空（不取消任务，循环已经换了）。"""
    _tasks.clear()
    _started.clear()
    _errors.clear()
