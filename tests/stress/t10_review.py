"""审阅质量：能不能真的看出问题，而不是只会说"不错"。

会调真实模型，单轮约 20-60 秒。这类用例的价值在于：宁可报得少，也别瞎报。
"""

from .harness import cleanup, fresh_project

BASE = """林知夏推开病房门，陈屿正靠着床头看窗外。她走过去，把病历夹放在床头柜上。
“今天感觉怎么样？”她问。
“还行。”他说，没回头。
她低头翻了翻单子，笔在纸上停了一下。走廊尽头传来推车的声音。
“明天做检查。”她说。
“嗯。”他应了一声。窗外有风，把窗帘吹起来一角。"""


def _project_with_duplicate() -> str:
    from snevol.project import store

    pid = fresh_project("审阅重复检测")
    ch1 = store.add_chapter(pid, "第一章")
    store.write_chapter(pid, ch1.id, BASE * 3)

    copy = (BASE.replace("林知夏", "苏念").replace("陈屿", "老周")
                .replace("病房", "办公室").replace("病历夹", "文件夹"))
    ch2 = store.add_chapter(pid, "第二章")
    store.write_chapter(pid, ch2.id, copy + "她把窗关上，又打开。她站在门口看了他一会儿，才走。" * 2)

    with store.transaction(pid) as p:
        p.characters = [store.Character(id=f"c{i}", name=n, role="主角")
                        for i, n in enumerate(["林知夏", "陈屿", "苏念", "老周"], 1)]
        p.chapters[0].summary = "林知夏进病房问陈屿情况，交代明天检查。"
        p.chapters[1].summary = "苏念进办公室问老周情况，交代明天检查。"
    return pid


def detects_cross_chapter_repeat():
    """换名复制上一章，必须报 repeat。"""
    import asyncio

    from snevol.project import review, store

    pid = _project_with_duplicate()
    p = store.get(pid)
    text = store.read_chapter(pid, "ch002")
    r = asyncio.run(review.review(p, "ch002", text))
    cleanup(pid)

    types = {i["type"] for i in r["issues"]}
    assert "repeat" in types, f"没报跨章重复，只报了 {types}"
    assert r["verdict"] == "revise", "重复成这样还判通过"
    return f"{r['hard']} 硬，类型 {sorted(types)}"


def clean_chapter_passes():
    """正常写的章节不该被乱报。"""
    import asyncio

    from snevol.project import review, store

    pid = fresh_project("审阅正常章节")
    ch = store.add_chapter(pid, "雨夜")
    # 三段各不相同的正文，避免"自己重复自己"被误判为问题
    store.write_chapter(pid, ch.id, (
        "雨是从后半夜开始的。\n\n沈砚把窗推开一条缝，湿气涌进来，带着巷子里煤灰的味道。"
        "他伸手去摸桌角的灯，指尖碰到灯座，是冷的。\n\n“点不着。”黑暗里有人说。\n\n"
        "他收回手，在衣襟上擦了擦。\n\n“那就别点了。”\n\n"
        "椅子腿在地上刮了一声。他坐下，背对着那片黑暗。\n\n"
        "第二天他去镇上买灯芯，铺子关着门，门板上贴了张纸，字被雨泡糊了。"
        "他站了一会儿，转身往回走，路过桥头时买了两块桂花糕。\n\n"
        "下午周姨来敲门，说东厢的瓦该换了。他应了一声，没抬头。"
        "她站在门口看了他一阵，说你这屋子潮，人住久了要生病。\n\n"
        "傍晚他把灯拆开，灯芯是新的，铜座里却积了一层黑。他拿布条一点点擦，"
        "擦到第三遍的时候，忽然想起这盏灯是母亲留下的。\n\n"
        "夜里他又点了一次。火苗窜起来，只有豆大，照不亮桌面，但确实是亮的。\n"
    ))
    with store.transaction(pid) as p:
        p.characters = [store.Character(id="c1", name="沈砚", role="主角")]
        p.chapters[0].summary = "沈砚夜回旧宅，灯点不着，与黑暗中的声音对话。"

    p = store.get(pid)
    text = store.read_chapter(pid, ch.id)
    r = asyncio.run(review.review(p, ch.id, text))
    cleanup(pid)

    hard = [i for i in r["issues"] if i["severity"] == "hard"]
    assert not hard, f"干净章节被报硬伤：{[i['detail'][:40] for i in hard]}"
    return f"{r['soft']} 条软建议"


CASES = [
    ("跨章重复能被抓", detects_cross_chapter_repeat),
    ("干净章节不乱报", clean_chapter_passes),
]
