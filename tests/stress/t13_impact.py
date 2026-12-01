"""修改影响分析：改一章会不会把别处改崩。"""

from .harness import cleanup, fresh_project


def _build() -> str:
    """三章：第一章确立细节，第二章复述它，第三章无关。"""
    from snevol.project import store

    pid = fresh_project("影响分析")
    ch1 = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch1.id,
        "他砸的是学校东门报刊亭的玻璃，手腕被划开一道口子，缝了九针。\n" * 6)
    ch2 = store.add_chapter(pid, "第二章")
    store.write_chapter(pid, ch2.id,
        "她盯着他左手腕那道疤，想起当年缝了九针的事，一句话也说不出来。\n" * 6)
    ch3 = store.add_chapter(pid, "第三章")
    store.write_chapter(pid, ch3.id,
        "窗外下雨了，他把窗关上，又打开，最后还是留着一条缝。\n" * 6)

    with store.transaction(pid) as p:
        p.characters = [store.Character(id="c1", name="林知夏", role="主角"),
                        store.Character(id="c2", name="陈屿", role="主角")]
        p.facts = [
            store.Fact(key="陈屿.外形", value="左手腕缝了九针", chapter=ch1.id, entity="陈屿"),
            store.Fact(key="事故.地点", value="学校东门报刊亭", chapter=ch1.id, entity="陈屿"),
        ]
        p.debts = [store.Debt(id="d1", name="手腕上的疤", planted=ch1.id, due=ch2.id)]
        p.chapters[0].cast = ["c1", "c2"]
        p.chapters[1].cast = ["c1", "c2"]
    return pid


def finds_echo_chapter():
    """第二章正文复述了第一章的细节，必须指出来。"""
    from snevol.project import impact, store

    pid = _build()
    r = impact.analyze(store.get(pid), "ch001")
    cleanup(pid)

    ids = [c["chapter"] for c in r.echo_chapters]
    assert "ch002" in ids, f"没找到复述它的第二章，回声={ids}"
    assert "ch003" in ids or len(ids) == 1, f"误报了无关章节：{ids}"
    hits = next(c["hit"] for c in r.echo_chapters if c["chapter"] == "ch002")
    assert any("九针" in h for h in hits), f"命中词不对：{hits}"
    return f"回声 {ids} / 命中 {hits}"


def unrelated_chapter_is_quiet():
    """只改第三章，不该牵连前两章。"""
    from snevol.project import impact, store

    pid = _build()
    r = impact.analyze(store.get(pid), "ch003")
    cleanup(pid)
    assert not r.echo_chapters, f"无关章节却报了回声：{r.echo_chapters}"
    assert r.to_dict()["risk"] == "low", "风险等级应为 low"
    return "无回声，风险 low"


def reports_debts():
    """伏笔的埋设点要出现在影响清单里。"""
    from snevol.project import impact, store

    pid = _build()
    r = impact.analyze(store.get(pid), "ch001")
    cleanup(pid)
    assert r.debts, "没列出伏笔"
    assert r.debts[0]["role"] == "埋", f"伏笔角色错：{r.debts[0]}"
    assert any("伏笔" in a or "回收" in a for a in r.actions), f"建议里没提伏笔：{r.actions}"
    return r.actions[-1][:40]


def shared_key_detected():
    """两章用了同一个事实键，改一处必须提醒另一处。"""
    from snevol.project import impact, store

    pid = fresh_project("共用键")
    for i in (1, 2):
        ch = store.add_chapter(pid, f"第{i}章")
        store.write_chapter(pid, ch.id, "正文内容。" * 200)
    with store.transaction(pid) as p:
        p.facts = [
            store.Fact(key="陈屿.外形", value="缝了九针", chapter="ch001", entity="陈屿"),
            store.Fact(key="陈屿.外形", value="缝了六针", chapter="ch002", entity="陈屿"),
        ]
    r = impact.analyze(store.get(pid), "ch001")
    cleanup(pid)

    assert r.shared_keys, "没识别出共用 key"
    item = r.shared_keys[0]
    assert item["key"] == "陈屿.外形"
    assert item["elsewhere"], "没列出别处的值"
    assert r.to_dict()["risk"] == "high"
    return f"{item['key']}：这里「{item['here']}」vs {item['elsewhere'][0]['chapter']}「{item['elsewhere'][0]['value']}」"


CASES = [
    ("找出复述章节", finds_echo_chapter),
    ("无关章节不误报", unrelated_chapter_is_quiet),
    ("伏笔进清单", reports_debts),
    ("共用键告警", shared_key_detected),
]
