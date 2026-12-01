"""HTTP 层压测：真起一条 uvicorn，走真实 socket / 真实 SSE。

和 t01–t04 的区别：那些直接调 store / pipeline，验的是业务函数；
这一层验的是**用户真的会遇到的形状** —— 鉴权、并发连接、超大 body、
畸形 JSON、URL 编码穿越、SSE 断流。路由层的坑（比如把 ValueError 变成 500）
只有走 HTTP 才看得见。

隔离：harness 已经把 SNEVOL_HOME 指到 .runtime/stress-home，这里再起一个
随机端口、随机 token 的实例，不碰用户正在跑的那一份。
"""

from __future__ import annotations

import concurrent.futures as cf
import json
import threading
import time
import uuid

from .harness import assert_isolated, cleanup, fresh_project, purge_stale

TOKEN = "stress-" + uuid.uuid4().hex[:12]
_state: dict[str, object] = {}


def _server() -> tuple[str, object]:
    """起一个后台 uvicorn（只起一次），返回 (base_url, client)。

    若设了 `SNEVOL_ENGINE_URL`，就**不再自己起服务**，而是把这套用例打到外部引擎上。
    这样同一份用例可以压 Python 版，也可以压 Dart 版（重构期的 A/B 手段）。
    """
    import os

    import httpx

    if "base" not in _state:
        external = os.environ.get("SNEVOL_ENGINE_URL", "").strip()
        token = os.environ.get("SNEVOL_ENGINE_TOKEN", TOKEN) if external else TOKEN
        if external:
            base = external.rstrip("/")
            client = httpx.Client(
                base_url=base,
                headers={"x-snevol-token": token},
                timeout=httpx.Timeout(60.0, connect=5.0),
                trust_env=False,
            )
            _state.update(base=base, client=client, server=None, token=token,
                          external=True)
            return base, client

        import uvicorn

        from snevol.api.app import create_app

        assert_isolated()
        app = create_app(TOKEN)
        config = uvicorn.Config(app, host="127.0.0.1", port=0,
                                log_level="critical", access_log=False, lifespan="on")
        server = uvicorn.Server(config)
        th = threading.Thread(target=server.run, name="stress-http", daemon=True)
        th.start()
        deadline = time.time() + 20
        while not server.started:
            if time.time() > deadline or not th.is_alive():
                raise AssertionError("压力用引擎没起来")
            time.sleep(0.02)
        port = server.servers[0].sockets[0].getsockname()[1]
        client = httpx.Client(
            base_url=f"http://127.0.0.1:{port}",
            headers={"x-snevol-token": TOKEN},
            timeout=httpx.Timeout(60.0, connect=5.0),
            trust_env=False,          # 本机代理会拦 127.0.0.1
        )
        _state["base"] = f"http://127.0.0.1:{port}"
        _state["client"] = client
        _state["server"] = server
        _state["token"] = TOKEN
    return str(_state["base"]), _state["client"]


def _c() -> object:
    from snevol.api import app  # noqa: F401 - 触发路径初始化

    return _server()[1]


def _pid(client, title: str) -> str:
    r = client.post("/v1/projects", json={"title": title})
    assert r.status_code == 200, f"建书失败 {r.status_code} {r.text[:200]}"
    return r.json()["project"]["id"]


def _cid(client, pid: str, title: str) -> str:
    r = client.post(f"/v1/projects/{pid}/chapters", json={"title": title})
    assert r.status_code == 200, f"建章失败 {r.status_code} {r.text[:200]}"
    return r.json()["chapter"]["id"]


# ---------------------------------------------------------------- 鉴权

def auth_required():
    """没有 token / 错 token 一律 401；/health 不设门槛（宿主探活用）。"""
    import httpx

    _, client = _server()
    anon = httpx.Client(base_url=str(_state["base"]), trust_env=False, timeout=10)
    try:
        r1 = anon.get("/v1/projects")
        r2 = anon.get("/health")
        r3 = anon.get("/v1/projects",
                      headers={"x-snevol-token": "wrong"})
    finally:
        anon.close()
    assert r1.status_code == 401, f"无 token 竟然放行：{r1.status_code}"
    assert r3.status_code == 401, f"错 token 竟然放行：{r3.status_code}"
    assert r2.status_code == 200 and r2.json().get("ok"), "健康检查被鉴权挡住了"
    return f"401/401/200，version={r2.json().get('version')}"


# ---------------------------------------------------------------- 并发

def concurrent_saves():
    """30 路并发保存各自的章节：全 200，且内容不串。"""
    client = _c()
    pid = _fresh("HTTP 并发保存")
    cids = [_cid(client, pid, f"第{i}章") for i in range(30)]

    def put(args):
        cid, i = args
        body = {"content": f"{i:02d}-" + "字" * 800}
        return i, client.put(f"/v1/projects/{pid}/chapters/{cid}", json=body)

    with cf.ThreadPoolExecutor(max_workers=12) as pool:
        results = list(pool.map(put, zip(cids, range(30))))

    bad = [(i, r.status_code) for i, r in results if r.status_code != 200]
    assert not bad, f"有请求失败：{bad[:5]}"
    for i, cid in enumerate(cids):
        got = client.get(f"/v1/projects/{pid}/chapters/{cid}").json()["content"]
        assert got.startswith(f"{i:02d}-"), f"{cid} 内容串了：{got[:8]}"
    cleanup(pid)
    return "30/30 写入正确"


def concurrent_create_same_title():
    """10 路并发建同名书：必须是 10 个不同目录，不能互相覆盖。"""
    client = _c()
    before = _project_dirs()

    def post(_i):
        return client.post("/v1/projects", json={"title": "HTTP 撞名书"})

    with cf.ThreadPoolExecutor(max_workers=10) as pool:
        rs = list(pool.map(post, range(10)))

    assert all(r.status_code == 200 for r in rs), \
        f"有建书失败：{[r.status_code for r in rs if r.status_code != 200]}"
    ids = {r.json()["project"]["id"] for r in rs}
    added = _project_dirs() - before
    for pid in added:
        cleanup(pid)
    assert len(ids) == 10, f"只拿到 {len(ids)} 个不同 id：{sorted(ids)}"
    assert len(added) == 10, f"目录只多了 {len(added)} 个"
    return f"{len(ids)} 本独立成书"


def mixed_concurrent_mutation():
    """建章 / 保存 / 删章同时打：不允许 5xx，最后状态自洽。"""
    client = _c()
    pid = _fresh("HTTP 混合并发")
    base_ids = [_cid(client, pid, f"底{i}") for i in range(5)]

    def worker(n: int):
        name = f"w{n}"
        codes = []
        r = client.post(f"/v1/projects/{pid}/chapters", json={"title": name})
        codes.append(r.status_code)
        if r.status_code == 200:
            cid = r.json()["chapter"]["id"]
            codes.append(client.put(f"/v1/projects/{pid}/chapters/{cid}",
                                    json={"content": "内容" * 300}).status_code)
            codes.append(client.delete(f"/v1/projects/{pid}/chapters/{cid}").status_code)
        codes.append(client.get(f"/v1/projects/{pid}").status_code)
        return codes

    with cf.ThreadPoolExecutor(max_workers=8) as pool:
        all_codes = [c for codes in pool.map(worker, range(8)) for c in codes]

    five_xx = [c for c in all_codes if c >= 500]
    assert not five_xx, f"出现 {len(five_xx)} 个 5xx"
    proj = client.get(f"/v1/projects/{pid}").json()["project"]
    ids = [c["id"] for c in proj["chapters"]]
    assert len(ids) == len(set(ids)), f"章节目录出现重复 id：{ids}"
    for cid in ids:
        assert client.get(f"/v1/projects/{pid}/chapters/{cid}").status_code == 200
    assert set(base_ids) <= set(ids), "底章被误删"
    cleanup(pid)
    return f"{len(all_codes)} 次调用无 5xx，剩 {len(ids)} 章"


# ---------------------------------------------------------------- 体积 / 格式

def oversized_body():
    """8MB 上限：刚好 8MB 能写，超一点必须 400 而不是 500 或截断。"""
    client = _c()
    pid = _fresh("HTTP 大章")
    cid = _cid(client, pid, "大章")

    ok_text = "字" * (8 * 1024 * 1024 // 3 - 10)      # 略小于 8MB（UTF-8 3 字节）
    r = client.put(f"/v1/projects/{pid}/chapters/{cid}", json={"content": ok_text})
    assert r.status_code == 200, f"合法大章被拒：{r.status_code} {r.text[:120]}"

    too_big = "字" * (9 * 1024 * 1024 // 3)
    r2 = client.put(f"/v1/projects/{pid}/chapters/{cid}", json={"content": too_big})
    assert r2.status_code == 400, f"超限正文应 400，实际 {r2.status_code}"
    kept = client.get(f"/v1/projects/{pid}/chapters/{cid}").json()["content"]
    assert len(kept) == len(ok_text), "超限写入把原文污染/截断了"
    cleanup(pid)
    return f"{len(ok_text)} 字写入，{len(too_big)} 字被拒且原文完整"


def malformed_json():
    """坏 JSON / 缺字段 / 类型不对：422 或 400，不能 500。"""
    client = _c()
    pid = _fresh("HTTP 坏请求")
    cases = [
        ("/v1/projects", "{not json"),
        ("/v1/projects", '{"title": 123}'),
        (f"/v1/projects/{pid}/find", '{"q": null}'),
        (f"/v1/projects/{pid}/transform", '{"op": "nope"}'),
    ]
    got = []
    for url, raw in cases:
        r = client.post(url, content=raw, headers={"content-type": "application/json"})
        got.append(r.status_code)
    cleanup(pid)
    assert not [c for c in got if c >= 500], f"坏请求打出 5xx：{got}"
    assert got[3] == 400, f"未知操作应 400（业务校验），实际 {got[3]}"
    return f"状态码 {got}"


def traversal_over_http():
    """URL 里塞穿越/保留名：404 或 400，绝不能读到目录外。"""
    client = _c()
    probes = [
        ("/v1/projects/..%2F..%2Fetc", 404),
        ("/v1/projects/CON", 404),
        ("/v1/projects/" + "a" * 200, 404),
    ]
    got = [client.get(u).status_code for u, _ in probes]
    for (u, want), code in zip(probes, got):
        assert code == want, f"{u} 期望 {want}，实际 {code}"
    # 章节 id 穿越：read_chapter 里 chapter_path 会抛 ValueError → 400
    pid = _fresh("HTTP 穿越")
    r = client.get(f"/v1/projects/{pid}/chapters/..%5C..%5Cproject")
    cleanup(pid)
    assert r.status_code in (400, 404), f"章节 id 穿越返回 {r.status_code}"
    return f"项目层 {got}，章节层 {r.status_code}"


# ---------------------------------------------------------------- SSE

def sse_error_is_wellformed():
    """模型名非法时，SSE 必须给出结构化 error 事件并正常收尾，不能挂住。"""
    client = _c()
    pid = _fresh("HTTP SSE")
    t0 = time.time()
    events = []
    with client.stream("POST", "/v1/agent/run",
                       json={"project_id": pid, "instruction": "写一段",
                             "model": "no-such/model"}) as resp:
        assert resp.status_code == 200, f"SSE 状态码 {resp.status_code}"
        for line in resp.iter_lines():
            if line.startswith("data: "):
                events.append(json.loads(line[6:]))
    took = time.time() - t0
    cleanup(pid)
    assert events, "SSE 一个事件都没有"
    kinds = [e.get("type") for e in events]
    assert "error" in kinds, f"没有 error 事件：{kinds}"
    assert took < 20, f"SSE 收尾太慢：{took:.1f}s"
    return f"{len(events)} 个事件 {kinds[:4]}，{took*1000:.0f}ms"


def sse_client_abort_is_clean():
    """客户端中途断开：引擎不能因此崩溃，后续请求照常。"""
    client = _c()
    pid = _fresh("HTTP SSE 中断")
    try:
        with client.stream("POST", "/v1/agent/run",
                           json={"project_id": pid, "instruction": "写一段",
                                 "model": "no-such/model"}) as resp:
            for line in resp.iter_lines():
                if line:
                    break        # 模拟用户点了停止
    except Exception:  # noqa: BLE001 - 断开本身可能抛，重点是引擎还活着
        pass
    r = client.get("/health")
    cleanup(pid)
    assert r.status_code == 200, f"断开后健康检查失败：{r.status_code}"
    return "断开后仍健康"


def server_survives_suite():
    """压完这一轮，实例还要能正常服务（没被打成半死）。"""
    client = _c()
    t0 = time.time()
    codes = [client.get("/v1/projects").status_code for _ in range(20)]
    took = (time.time() - t0) / 20 * 1000
    assert all(c == 200 for c in codes), f"有请求失败：{set(codes)}"
    assert took < 200, f"平均响应 {took:.0f}ms，明显退化"
    return f"20 次列表平均 {took:.0f}ms"


# ---------------------------------------------------------------- 工具

def _project_dirs() -> set[str]:
    from snevol.project import store

    if not store.PROJECTS_DIR.exists():
        return set()
    return {d.name for d in store.PROJECTS_DIR.iterdir() if d.is_dir()}


def _fresh(title: str) -> str:
    purge_stale()
    return fresh_project(title)


CASES = [
    ("鉴权边界", auth_required),
    ("并发保存不串", concurrent_saves),
    ("并发同名建书", concurrent_create_same_title),
    ("混合并发变更", mixed_concurrent_mutation),
    ("8MB 体积上限", oversized_body),
    ("畸形 JSON 不 500", malformed_json),
    ("URL 穿越拦截", traversal_over_http),
    ("SSE 错误可收尾", sse_error_is_wellformed),
    ("SSE 断连不崩", sse_client_abort_is_clean),
    ("压完仍健康", server_survives_suite),
]
