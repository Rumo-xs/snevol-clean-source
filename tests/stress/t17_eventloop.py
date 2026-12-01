"""事件循环阻塞：重活跑着的时候，别的请求还能不能动。

为什么单独一轮：单进程 uvicorn 只有一条事件循环。任何在 `async def` 里直接跑的
同步 CPU 活（全书替换、全书搜索、导出、体检）都会把循环占死 —— 表现是
「点了替换，整个软件卡住，连状态栏都不刷新」，而引擎没崩、CPU 也不高。

**这一轮的绝对阈值说明**：实测在一本 6MB / 12 章的书上，同步执行单项重活只占
循环 100–300ms，p95 判别不出差别 —— 也就是说，这条防线在今天的体量上不是
「修了一个现网故障」，而是**为百章书（30MB 级）留的余量**。所以判据不写死
「必须多少毫秒」的因果，只写「别的请求不能被拖成秒级」。
"""

from __future__ import annotations

import concurrent.futures as cf
import time

from . import t15_http as http

BIG_CHAPTERS = 12
BIG_CHARS = 400_000       # 每章约 400KB，整本 ~5MB


def _big_book(title: str) -> tuple[str, str]:
    """造一本够大的书（直接走 store，不经过 HTTP，省时间）。"""
    from snevol.project import store

    pid = http._fresh(title)
    cids = []
    body = ("他推开门，屋里没有人。窗外的雨下了一整夜。" * 8000)[:BIG_CHARS]
    for i in range(BIG_CHAPTERS):
        ch = store.add_chapter(pid, f"第{i + 1}章")
        store.write_chapter(pid, ch.id, body)
        cids.append(ch.id)
    return pid, body


def _probe_health(client, seconds: float = 1.5) -> list[float]:
    """在指定时间窗里连续打 /health，返回每次延迟（ms）。"""
    out: list[float] = []
    end = time.time() + seconds
    while time.time() < end:
        t = time.perf_counter()
        r = client.get("/health")
        out.append((time.perf_counter() - t) * 1000)
        assert r.status_code == 200, f"/health 返回 {r.status_code}"
        time.sleep(0.01)
    return out


def _p95(values: list[float]) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(len(ordered) * 0.95))]


def transform_does_not_freeze():
    """整本替换（5MB）期间 /health 的 p95 必须仍然很低。"""
    client = http._c()
    pid, _body = _big_book("阻塞-替换")

    with cf.ThreadPoolExecutor(max_workers=1) as pool:
        fut = pool.submit(client.post, f"/v1/projects/{pid}/transform",
                          json={"op": "indent"})
        time.sleep(0.05)
        lat = _probe_health(client, 1.2)
        resp = fut.result()

    http.cleanup(pid)
    assert resp.status_code == 200, f"替换失败 {resp.status_code} {resp.text[:120]}"
    hits = resp.json().get("hits", 0)
    assert hits > 0, "替换一处都没命中"
    p95 = _p95(lat)
    assert p95 < 150, f"替换期间 /health p95={p95:.0f}ms（事件循环被占住了）"
    return f"替换 {hits} 段，期间 /health p95={p95:.0f}ms，{len(lat)} 次"


def find_does_not_freeze():
    """全书搜索期间 /health 不能卡。"""
    client = http._c()
    pid, _body = _big_book("阻塞-搜索")

    with cf.ThreadPoolExecutor(max_workers=1) as pool:
        fut = pool.submit(client.post, f"/v1/projects/{pid}/find",
                          json={"q": "雨", "limit": 20})
        time.sleep(0.03)
        lat = _probe_health(client, 1.0)
        resp = fut.result()

    http.cleanup(pid)
    assert resp.status_code == 200, f"搜索失败 {resp.status_code}"
    p95 = _p95(lat)
    assert p95 < 150, f"搜索期间 /health p95={p95:.0f}ms"
    return f"命中 {resp.json().get('total')} 处，p95={p95:.0f}ms"


def export_does_not_freeze():
    """导出整本期间 /health 不能卡。"""
    client = http._c()
    pid, _body = _big_book("阻塞-导出")

    with cf.ThreadPoolExecutor(max_workers=1) as pool:
        fut = pool.submit(client.post, f"/v1/projects/{pid}/export",
                          json={"format": "txt"})
        time.sleep(0.03)
        lat = _probe_health(client, 0.8)
        resp = fut.result()

    http.cleanup(pid)
    assert resp.status_code == 200, f"导出失败 {resp.status_code} {resp.text[:120]}"
    p95 = _p95(lat)
    assert p95 < 150, f"导出期间 /health p95={p95:.0f}ms"
    return f"导出 {resp.json().get('chapters')} 章，p95={p95:.0f}ms"


def health_under_write_storm():
    """8 路并发保存大章时，/health 仍在可接受范围（写锁不该拖垮读）。"""
    client = http._c()
    pid = http._fresh("阻塞-写风暴")
    cids = [http._cid(client, pid, f"章{i}") for i in range(8)]
    body = "正文" * 60_000          # ~360KB

    def put(cid):
        return client.put(f"/v1/projects/{pid}/chapters/{cid}", json={"content": body})

    with cf.ThreadPoolExecutor(max_workers=8) as pool:
        futs = [pool.submit(put, cid) for cid in cids]
        lat = _probe_health(client, 1.0)
        codes = [f.result().status_code for f in futs]

    http.cleanup(pid)
    assert all(c == 200 for c in codes), f"有保存失败：{codes}"
    p95 = _p95(lat)
    assert p95 < 400, f"并发写期间 /health p95={p95:.0f}ms（fsync/锁把循环拖住了）"
    return f"8 路写入，/health p95={p95:.0f}ms"


CASES = [
    ("整本替换不冻结", transform_does_not_freeze),
    ("全书搜索不冻结", find_does_not_freeze),
    ("导出不冻结", export_does_not_freeze),
    ("并发写不拖垮健康检查", health_under_write_storm),
]
