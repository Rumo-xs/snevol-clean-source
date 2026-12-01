"""一致性机制本身：key 归一化、冲突分级、状态取最近。"""

from __future__ import annotations

from .harness import cleanup, fresh_project


def key_normalization():
    from snevol.project.facts import normalize_key

    cases = {
        "陈屿.膝盖.疤": "陈屿.外形",
        "陈屿.疤.外貌": "陈屿.外形",
        "陈屿.疤.位置": "陈屿.外形",
        "陈屿.年龄": "陈屿.身份",
        "事故.地点": "事故.地点",
    }
    bad = {k: (v, normalize_key(k)) for k, v in cases.items() if normalize_key(k) != v}
    assert not bad, f"归一化错误：{bad}"
    return f"{len(cases)}/{len(cases)} 正确"


def severity_classification():
    from snevol.project.facts import severity

    assert severity("膝盖有疤，缝六针", "左手缝九针") == "hard", "数字不同应判 hard"
    assert severity("砸的是报刊亭的玻璃", "去火车站砸玻璃") == "hard", "专名不同应判 hard"
    assert severity("手腕有旧疤", "手腕内侧一道浅色细长旧疤") == "soft", "措辞不同应判 soft"
    return "三类判定正确"


def conflict_detection():
    from snevol.project.facts import conflict

    assert conflict("缝了九针", "缝了六针") is True
    assert conflict("缝了九针", "缝了九针，位置在手腕") is False, "包含关系不算冲突"
    assert conflict("缝了九针", "缝了九针") is False
    return "包含/相同/冲突 三分正确"


def latest_state_before_chapter():
    """写第 10 章，要拿到第 9 章末尾的状态，不是第 3 章的。"""
    from snevol.project import state as state_mod
    from snevol.project import store

    pid = fresh_project("状态取最近")
    for i in range(1, 11):
        store.add_chapter(pid, f"第{i}章")
    with store.transaction(pid) as p:
        for i in (3, 7, 9):
            p.states.append(store.CharState(
                character="林知夏", chapter=f"ch{i:03d}",
                location=f"地点{i}", condition=f"状态{i}"))
        store.save(p)

    p = store.get(pid)
    latest = state_mod.latest_before(p, "ch010")
    cleanup(pid)
    assert len(latest) == 1, f"应只取每人一条，实际 {len(latest)}"
    assert latest[0].location == "地点9", f"取到了 {latest[0].location}"
    return "取到 ch009 状态"


def character_dedup_by_alias():
    """「护士」应并入「急诊护士」，不能另建一个。"""
    from snevol.project.absorb import _alias_of
    from snevol.project.store import Character, Project

    p = Project(id="x", characters=[
        Character(id="c1", name="急诊护士"),
        Character(id="c2", name="病房护士"),
    ])
    hit = _alias_of(p, "护士")
    none = _alias_of(p, "病房护士")
    assert hit is not None and hit.name == "急诊护士", "简称没归并"
    assert none is None, "完整名不该被当成别名"
    assert "护士" in hit.aliases, "别名没记下来"
    return "并入急诊护士"


def generic_names_skipped():
    from snevol.project.absorb import GENERIC

    must = {"护士", "医生", "司机", "路人"}
    missing = must - GENERIC
    assert not missing, f"泛称白名单缺：{missing}"
    return f"{len(GENERIC)} 个泛称"


def context_budget_respected():
    """100 章规模下，上下文总量不能突破预算。"""
    from snevol.project import context, store

    pid = fresh_project("上下文预算")
    with store.transaction(pid) as p:
        p.premise = "前提" * 300
        p.characters = [store.Character(id=f"c{i}", name=f"角色{i}", personality="性格" * 20)
                        for i in range(1, 11)]
        for i in range(1, 101):
            p.chapters.append(store.Chapter(
                id=f"ch{i:03d}", title=f"第{i}章", order=i,
                summary="梗概" * 40, words=3000, volume=min(5, (i - 1) // 20 + 1)))
        for i in range(1, 6):
            p.volumes.append(store.Volume(index=i, title=f"第{i}卷", summary="卷摘要" * 40))
        for i in range(1, 301):
            p.facts.append(store.Fact(key=f"角色{i % 10}.外形", value="值" * 10,
                                      chapter=f"ch{i % 100:03d}", entity=f"角色{i % 10}"))
        for i in range(1, 301):
            p.states.append(store.CharState(character=f"角色{i % 10}",
                                            chapter=f"ch{i % 100:03d}",
                                            location="某地", condition="某状态"))

    p = store.get(pid)
    pack = context.assemble(p, task="write", instruction="写第101章", chapter_id="ch100")
    cleanup(pid)
    # 预算合计约 3500 token，允许 30% 浮动（指令不截断）
    assert pack.total_tokens < 5000, f"上下文 {pack.total_tokens} token，超预算"
    return f"{pack.total_tokens} token / {len(pack.blocks)} 块"


CASES = [
    ("事实 key 归一化", key_normalization),
    ("冲突分级", severity_classification),
    ("冲突判定", conflict_detection),
    ("状态取最近一章", latest_state_before_chapter),
    ("角色别名归并", character_dedup_by_alias),
    ("泛称过滤名单", generic_names_skipped),
    ("百章上下文预算", context_budget_respected),
]
