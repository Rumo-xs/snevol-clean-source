"""文风档案：能不能把"这本书长什么样"量化出来，并且真的影响下一本。"""

from .harness import cleanup, fresh_project

SAMPLE = """他把杯子放下。“走吧。”她说。

走廊很长，灯只开了一半，尽头那扇窗户外头是黑的天。他走在她后面半步远，
看着她后颈那一小片白。

“你什么时候知道的？”他问。

“昨天。”她没回头，“值班的时候翻到的。”

他停下来。她也停了，转过身，手插在白大褂口袋里，等他说话。走廊尽头有风，
把她的头发吹起来一缕。

“什么时候的事？”他又问了一遍，声音低下去。
"""


def analyze_quantifies():
    from snevol.project import style

    prof = style.analyze([SAMPLE], "测试样本")
    assert prof.sentences >= 8, f"只切出 {prof.sentences} 句"
    assert 5 <= prof.avg_sentence <= 40, f"平均句长 {prof.avg_sentence} 不合理"
    assert 0 < prof.short_ratio <= 1, "短句比例越界"
    assert 0 < prof.dialogue_ratio <= 1, "对话比例越界"
    return f"句长 {prof.avg_sentence:.0f} / 短句 {prof.short_ratio:.0%} / 对话 {prof.dialogue_ratio:.0%}"


def tic_detection():
    """「名字+单字动词」要识别成句式模板，不是口癖。"""
    from snevol.project import style

    text = "林知夏说了一句话。" * 20 + "林知夏站起来。" * 10 + "窗外的雨下得很大。" * 10
    prof = style.analyze([text], "模板测试", ["林知夏"])
    assert prof.tics, f"没识别出句式模板，phrases={prof.phrases}"
    assert any(t.startswith("林知夏") for t in prof.tics), prof.tics
    assert not any(p.startswith("林知夏") for p in prof.phrases), \
        f"人名模板混进了口癖：{prof.phrases}"
    return f"模板 {prof.tics[:3]}"


def prompt_block_has_numbers():
    from snevol.project import style

    text = "他说。她说。雨停了。天亮了。" * 30
    prof = style.analyze([text], "锚点测试", ["他"])
    block = prof.prompt_block()
    assert "平均句长" in block, "锚点里没有句长"
    assert "短句" in block, "锚点里没有短句占比"
    assert "文风锚点" in block
    return f"{len(block)} 字"


def save_and_reload():
    from snevol.project import style

    prof = style.analyze([SAMPLE], "档案读写")
    path = style.save(prof)
    back = style.load("档案读写")
    assert back is not None, "读不回来"
    assert abs(back.avg_sentence - prof.avg_sentence) < 0.01, "数值失真"
    assert back.tics == prof.tics, "模板列表不一致"
    path.unlink(missing_ok=True)
    return "存读一致"


def bind_profile_to_project():
    from snevol.project import store, style

    pid = fresh_project("文风绑定")
    prof = style.analyze([SAMPLE], "可绑定档")
    style.save(prof)
    with store.transaction(pid) as p:
        p.style_profile = "可绑定档"

    p = store.get(pid)
    got = style.resolve(p)
    cleanup(pid)
    assert got is not None, "绑定了却取不到"
    assert got.name == "可绑定档"
    assert got.prompt_block(), "取到了但锚点为空"
    (style.PROFILE_DIR / "可绑定档.json").unlink(missing_ok=True)
    return f"锚点 {len(got.prompt_block())} 字"


def empty_text_no_crash():
    from snevol.project import style

    prof = style.analyze([], "空")
    assert prof.sentences == 0
    assert prof.prompt_block() == "", "样本不足时不该产出锚点"
    return "空输入返回空锚点"


CASES = [
    ("文风可量化", analyze_quantifies),
    ("句式模板识别", tic_detection),
    ("锚点含具体数字", prompt_block_has_numbers),
    ("档案存读一致", save_and_reload),
    ("绑定到项目", bind_profile_to_project),
    ("空输入不崩", empty_text_no_crash),
]
