"""作品体检：结构层面的问题能不能查出来，误报能不能控住。"""

from .harness import cleanup, fresh_project


def _make(dialog_lines: list[tuple[str, str]], scenes: list[str] | None = None,
          lengths: list[int] | None = None) -> str:
    """造一个项目：指定每个角色说什么、每章在哪儿、每章多长。"""
    from snevol.project import store

    pid = fresh_project("体检样本")
    chars = sorted({n for n, _ in dialog_lines}) or ["老王"]
    with store.transaction(pid) as p:
        p.characters = [store.Character(id=f"c{i}", name=n, role="配角")
                        for i, n in enumerate(chars, 1)]

    by_ch = max(1, len(dialog_lines) // 6)
    for i in range(0, max(1, len(dialog_lines)), by_ch):
        chunk = dialog_lines[i:i + by_ch]
        ch = store.add_chapter(pid, f"第{i//by_ch+1}章")
        body = "\n\n".join(f"{who}说：“{line}”" for who, line in chunk)
        if lengths and i // by_ch < len(lengths):
            pad = "雨下得很大。" * max(0, lengths[i // by_ch] // 6)
            body = body + "\n\n" + pad
        store.write_chapter(pid, ch.id, body)
        if scenes and i // by_ch < len(scenes):
            with store.transaction(pid) as p:
                c = p.chapter(ch.id)
                c.scenes = [store.Scene(id="s1", location=scenes[i // by_ch], intent="")]
    return pid


def detects_similar_dialogue():
    """两个角色说话长度、语气几乎一样，应当提示。"""
    from snevol.project import health, store

    lines = []
    for i in range(8):
        lines.append(("老王", f"今天天气不错我们出去走走吧{i}"))
        lines.append(("小李", f"好啊那就出去走走正好我也想动动{i}"))
    pid = _make(lines)
    p = store.get(pid)
    r = health.diagnose(p)
    cleanup(pid)
    same = [f for f in r.findings if f.kind == "dialog"]
    assert same, f"没查出说话太像，统计 {r.stats.get('dialog_lines')}"
    return same[0].title


def distinct_dialogue_passes():
    """说话方式差得远，不该报。"""
    from snevol.project import health, store

    lines = []
    for i in range(8):
        lines.append(("老王", f"嗯。{i}"))
        lines.append(("小李", f"我跟你说，这件事从头到尾都不对劲，你有没有想过为什么会这样？{i}"))
    pid = _make(lines)
    p = store.get(pid)
    r = health.diagnose(p)
    cleanup(pid)
    same = [f for f in r.findings if f.kind == "dialog"]
    assert not same, f"误报：{same[0].detail[:60]}"
    return f"静默（{r.stats['dialog_lines']}）"


def detects_scene_run():
    """连续三章同一地点，要提示。"""
    from snevol.project import health, store

    lines = [(n, f"说一句话{i}") for i in range(3) for n in ("老王", "小李")]
    pid = _make(lines, scenes=["病房", "病房", "病房"])
    p = store.get(pid)
    r = health.diagnose(p)
    cleanup(pid)
    hit = [f for f in r.findings if f.kind == "scene"]
    assert hit, f"没查出场景重复，stats={r.stats.get('scene_run')}"
    return hit[0].detail[:40]


def detects_short_chapter():
    from snevol.project import health, store

    lines = [(n, f"说一句话{i}") for i in range(10) for n in ("老王", "小李")]
    pid = _make(lines, lengths=[3000, 3000, 3000, 3000, 3000, 200])
    p = store.get(pid)
    r = health.diagnose(p)
    cleanup(pid)
    hit = [f for f in r.findings if f.kind == "length"]
    assert hit, f"没查出短章，stats={r.stats.get('words')}"
    return hit[0].title


def overdue_debt_flagged():
    from snevol.project import health, store

    pid = fresh_project("过期伏笔")
    for i in range(1, 9):
        ch = store.add_chapter(pid, f"第{i}章")
        store.write_chapter(pid, ch.id, "内容" * 300)
    with store.transaction(pid) as p:
        p.debts = [store.Debt(id="d1", name="某条线索", planted="ch001", due="ch003")]
    p = store.get(pid)
    r = health.diagnose(p)
    cleanup(pid)
    hard = [f for f in r.hard if f.kind == "debt"]
    assert hard, "过期伏笔没有报硬伤"
    return hard[0].title


CASES = [
    ("说话太像能查出", detects_similar_dialogue),
    ("说话不同不误报", distinct_dialogue_passes),
    ("场景连章能查出", detects_scene_run),
    ("短章能查出", detects_short_chapter),
    ("过期伏笔报硬伤", overdue_debt_flagged),
]
