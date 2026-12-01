"""层级架构：主代理会不会委派，子代理会不会越权。"""

import asyncio
import json
import time
import urllib.request

from .harness import cleanup, fresh_project

BASE = "http://127.0.0.1:8787"
TOKEN = "<DEV_TOKEN_PLACEHOLDER>"
MODEL = "jethub/buddy-ds-v41-flash"


def _seed_project() -> str:
    from snevol.project import store

    pid = fresh_project("层级委派")
    # 五章、每章 1200 字左右：自己读完会占掉大半上下文，委派才划算
    for i in range(1, 6):
        ch = store.add_chapter(pid, f"第{i}章")
        body = (f"第{i}天，李四蹲在门口抽烟。王五从巷子那头过来，手里拎着一个布包。\n"
                "“你怎么来了。”李四把烟头摁在墙根上。\n"
                "王五没答，把布包放在台阶上，解开，里面是几件旧衣裳和一张叠了三折的纸。\n") * 12
        store.write_chapter(pid, ch.id, body)
    with store.transaction(pid) as p:
        p.premise = "两个旧友在巷子里重逢，王五带来一个布包。"
        p.characters = [
            store.Character(id="c1", name="李四", role="主角"),
            store.Character(id="c2", name="王五", role="配角"),
        ]
        for i, ch in enumerate(p.chapters, 1):
            ch.summary = f"第{i}天，王五带着布包来找李四，包里是旧衣裳和一张纸。"
    return pid


def delegate_to_researcher():
    """明确要求查证时，主代理应当委派给资料员，而不是自己读五章。"""
    pid = _seed_project()
    try:
        body = json.dumps({
            "project_id": pid,
            # 故意不写"必须委派"：验证路由能不能替模型做这个判断
            "instruction": ("通读全书，查清楚王五的布包最早出现在哪一章、"
                            "每次出现时里面装的是什么、前后有没有变化。"),
            "model": MODEL,
        }).encode()
        req = urllib.request.Request(f"{BASE}/v1/agent/run", data=body,
                                     headers={"x-snevol-token": TOKEN,
                                              "content-type": "application/json"})
        delegated: list[str] = []
        tool_names: list[str] = []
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
                if ev.get("type") == "delegate_start":
                    delegated.append(ev.get("agent", ""))
                elif ev.get("type") == "tool_call":
                    tool_names.append(ev.get("name", ""))
                elif ev.get("type") == "final":
                    final = ev.get("content", "")
                    break
                elif ev.get("type") == "error":
                    raise AssertionError(f"agent 报错：{ev.get('message')}")
    finally:
        cleanup(pid)

    assert delegated, f"没有触发委派，主代理自己调了 {tool_names}"
    assert "researcher" in delegated, f"委派给了 {delegated}"
    assert final.strip(), "没有最终回复"
    return f"委派给 {delegated}，{int(time.time()-t0)}s"


def route_hints_are_correct():
    """规则路由：该派的派，不该派的别乱指。"""
    from snevol.agent import router

    cases = {
        "通读全书，查清楚布包最早出现在哪一章": "researcher",
        "给第四章写一个 300 字的开头": "drafter",
        "审一下第三章有没有硬伤": "reviewer",
        "排一下接下来五章": "planner",
    }
    bad = {}
    for text, want in cases.items():
        got = router.suggest(text)
        if got is None or got.agent != want:
            bad[text[:16]] = (want, got.agent if got else None)
    assert not bad, f"路由判错：{bad}"

    # 简单提问不该被硬派给子代理
    for text in ["林知夏是做什么工作的", "把这段改得再冷一点", "现在写到第几章了"]:
        assert router.suggest(text) is None, f"「{text}」不该被路由"
    return f"{len(cases)} 条命中 + 3 条不误判"


def route_hints_are_correct():
    """规则路由：该派的派，不该派的别乱指。"""
    from snevol.agent import router

    cases = {
        "通读全书，查清楚布包最早出现在哪一章": "researcher",
        "给第四章写一个 300 字的开头": "drafter",
        "审一下第三章有没有硬伤": "reviewer",
        "排一下接下来五章": "planner",
    }
    bad = {}
    for text, want in cases.items():
        got = router.suggest(text)
        if got is None or got.agent != want:
            bad[text[:16]] = (want, got.agent if got else None)
    assert not bad, f"路由判错：{bad}"

    # 简单提问不该被硬派给子代理
    for text in ["林知夏是做什么工作的", "把这段改得再冷一点", "现在写到第几章了"]:
        assert router.suggest(text) is None, f"「{text}」不该被路由"
    return f"{len(cases)} 条命中 + 3 条不误判"


def subagent_permission_guard():
    """子代理只能用自己的工具子集，越权要拒绝。"""
    from snevol.agent import subagents
    from snevol.agent import tools

    researcher = subagents.SUBAGENTS["researcher"]
    allowed = set(researcher.tools)
    assert "read_chapter" in allowed
    assert "write_chapter" not in allowed, "资料员不该有写权限"
    assert "create_chapter" not in allowed

    drafter = subagents.SUBAGENTS["drafter"]
    assert "write_chapter" in drafter.tools, "起草不能写就没意义"

    reviewer = subagents.SUBAGENTS["reviewer"]
    assert "write_chapter" not in reviewer.tools, "审稿不该能改稿"

    # 主代理的工具集不包含子代理专属能力，反之亦然
    all_tool_names = {t["function"]["name"] for t in tools.TOOLS}
    assert allowed <= all_tool_names, f"子代理用了不存在的工具：{allowed - all_tool_names}"
    return f"资料员 {len(allowed)} 项 / 起草 {len(drafter.tools)} 项"


def delegate_schema_valid():
    from snevol.agent import subagents

    schema = subagents.DELEGATE_SCHEMA["function"]
    assert schema["name"] == "delegate"
    params = schema["parameters"]
    assert "agent" in params["properties"] and "task" in params["properties"]
    enum = params["properties"]["agent"]["enum"]
    assert set(enum) == set(subagents.SUBAGENTS), "枚举与实际子代理不一致"
    assert params["required"] == ["agent", "task"]
    return f"{len(enum)} 个子代理可选"


def parallel_delegation():
    """互不依赖的两件事，应该同一轮发出去并行跑，而不是排队。"""
    pid = _seed_project()
    try:
        body = json.dumps({
            "project_id": pid,
            "instruction": ("两件事，互不依赖，同一轮一起发出去："
                            "一是通读全书查清王五的布包最早出现在哪一章、每次装什么；"
                            "二是审一遍第一章有没有硬伤。两件事同时派，不要排队。"),
            "model": MODEL,
        }).encode()
        req = urllib.request.Request(f"{BASE}/v1/agent/run", data=body,
                                     headers={"x-snevol-token": TOKEN,
                                              "content-type": "application/json"})
        batches: list[int] = []
        delegated: list[str] = []
        t0 = time.time()
        with urllib.request.urlopen(req, timeout=900) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                try:
                    ev = json.loads(line[5:].strip())
                except json.JSONDecodeError:
                    continue
                t = ev.get("type")
                if t == "parallel_start":
                    batches.append(ev.get("count", 0))
                elif t == "delegate_start" and ev.get("parallel"):
                    delegated.append(ev.get("agent", ""))
                elif t == "final":
                    break
                elif t == "error":
                    raise AssertionError(f"agent 报错：{ev.get('message')}")
        elapsed = time.time() - t0
    finally:
        cleanup(pid)

    assert batches, "没有触发并行委派"
    assert max(batches) >= 2, f"并行批次只有 {batches}"
    assert len(delegated) >= 2, f"并行委派的子代理只有 {delegated}"
    return f"{len(delegated)} 个并行，总耗时 {elapsed:.0f}s"


def parallel_delegation():
    """互不依赖的两件事，应该同一轮发出去并行跑，而不是排队。"""
    pid = _seed_project()
    try:
        body = json.dumps({
            "project_id": pid,
            "instruction": ("两件事，互不依赖，同一轮一起发出去："
                            "一是通读全书查清王五的布包最早出现在哪一章、每次装什么；"
                            "二是审一遍第一章有没有硬伤。两件事同时派，不要排队。"),
            "model": MODEL,
        }).encode()
        req = urllib.request.Request(f"{BASE}/v1/agent/run", data=body,
                                     headers={"x-snevol-token": TOKEN,
                                              "content-type": "application/json"})
        batches: list[int] = []
        delegated: list[str] = []
        t0 = time.time()
        with urllib.request.urlopen(req, timeout=900) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                try:
                    ev = json.loads(line[5:].strip())
                except json.JSONDecodeError:
                    continue
                t = ev.get("type")
                if t == "parallel_start":
                    batches.append(ev.get("count", 0))
                elif t == "delegate_start" and ev.get("parallel"):
                    delegated.append(ev.get("agent", ""))
                elif t == "final":
                    break
                elif t == "error":
                    raise AssertionError(f"agent 报错：{ev.get('message')}")
        elapsed = time.time() - t0
    finally:
        cleanup(pid)

    assert batches, "没有触发并行委派"
    assert max(batches) >= 2, f"并行批次只有 {batches}"
    assert len(delegated) >= 2, f"并行委派的子代理只有 {delegated}"
    return f"{len(delegated)} 个并行，总耗时 {elapsed:.0f}s"


def budget_guard():
    """token 超预算时必须停下并明说，不能悄悄烧完。"""
    pid = _seed_project()
    hit = None
    try:
        body = json.dumps({
            "project_id": pid,
            "instruction": "林知夏是做什么工作的？",
            "model": MODEL,
            "token_budget": 120,      # 故意调到极小，一次调用就超
        }).encode()
        req = urllib.request.Request(f"{BASE}/v1/agent/run", data=body,
                                     headers={"x-snevol-token": TOKEN,
                                              "content-type": "application/json"})
        with urllib.request.urlopen(req, timeout=300) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                try:
                    ev = json.loads(line[5:].strip())
                except json.JSONDecodeError:
                    continue
                if ev.get("type") == "budget_exceeded":
                    hit = ev
                    break
                if ev.get("type") == "final":
                    break
    finally:
        cleanup(pid)

    assert hit is not None, "超预算了却没发 budget_exceeded"
    assert hit["used"] > hit["limit"]
    return f"用了 {hit['used']} / 上限 {hit['limit']}"


CASES = [
    ("预算熔断", budget_guard),
    ("并行委派", parallel_delegation),
    ("并行委派", parallel_delegation),
    ("路由规则判定", route_hints_are_correct),
    ("主代理会委派", delegate_to_researcher),
    ("子代理权限隔离", subagent_permission_guard),
    ("委派参数合法", delegate_schema_valid),
]
