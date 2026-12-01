"""作品体检：不看文笔，看结构。

写小说最容易出问题的不是句子，是这几件事：
    对话遮住名字还认不认得出谁在说
    伏笔埋了一堆，收得完吗
    连续几章都在同一个地方
    章节长短忽长忽短

这些都能量化，不需要模型，跑一次几毫秒。
"""

from __future__ import annotations

import re
from collections import Counter
from dataclasses import dataclass, field

from .store import Project

_DIALOG_LINE = re.compile(r"^\s*[“\"「『](.+?)[”\"」』]", re.M)


@dataclass
class Finding:
    kind: str            # dialog / debt / scene / length
    level: str           # hard / soft
    title: str
    detail: str
    where: str = ""


@dataclass
class Report:
    findings: list[Finding] = field(default_factory=list)
    stats: dict = field(default_factory=dict)

    def add(self, kind: str, level: str, title: str, detail: str, where: str = "") -> None:
        self.findings.append(Finding(kind, level, title, detail, where))

    @property
    def hard(self) -> list[Finding]:
        return [f for f in self.findings if f.level == "hard"]


def _read(project: Project, cid: str) -> str:
    from . import store

    return store.read_chapter(project.id, cid)


def check_dialogue_identity(project: Project, report: Report) -> None:
    """遮住名字，不同角色的对话能不能区分开。

    做法：把每个角色的对话行摘出来，算它们的"说话指纹"（句长、语气词、标点）。
    如果两个人的指纹几乎一样，读者就分不出谁在说。
    """
    by_char: dict[str, list[str]] = {}
    names = [c.name for c in project.characters]

    for ch in project.ordered()[-20:]:
        text = _read(project, ch.id)
        if not text:
            continue
        # 用「名字 + 说/问/道」定位说话人，取紧随其后的引号内容
        for m in re.finditer(
            r"([\u4e00-\u9fa5]{2,4})(?:说|问|道|答|喊|笑)[^“\"「]{0,6}[“\"「]([^”\"」]{2,80})[”\"」]",
            text,
        ):
            who, line = m.group(1), m.group(2)
            if who in names:
                by_char.setdefault(who, []).append(line)

    report.stats["dialog_lines"] = {k: len(v) for k, v in by_char.items()}
    if len(by_char) < 2:
        return

    def fingerprint(lines: list[str]) -> tuple[float, float, float]:
        if not lines:
            return (0, 0, 0)
        avg_len = sum(len(x) for x in lines) / len(lines)
        q_ratio = sum(1 for x in lines if "？" in x or "?" in x) / len(lines)
        tail = Counter(x[-1] for x in lines if x)
        top = tail.most_common(1)[0][1] / len(lines) if tail else 0
        return (avg_len, q_ratio, top)

    fps = {k: fingerprint(v) for k, v in by_char.items() if len(v) >= 3}
    keys = list(fps)
    for i in range(len(keys)):
        for j in range(i + 1, len(keys)):
            a, b = keys[i], keys[j]
            fa, fb = fps[a], fps[b]
            dist = (abs(fa[0] - fb[0]) / 20 + abs(fa[1] - fb[1])
                    + abs(fa[2] - fb[2]))
            if dist < 0.35:
                report.add(
                    "dialog", "soft", "两个角色说话太像",
                    f"{a}（均长 {fa[0]:.0f} 字）和 {b}（均长 {fb[0]:.0f} 字）"
                    f"的对话句长、问句比例、结尾习惯几乎一致，遮住名字分不出来",
                )


def check_debt_pacing(project: Project, report: Report) -> None:
    """伏笔埋了收不收得完。"""
    open_debts = project.open_debts()
    total = len(project.debts)
    done = total - len(open_debts)
    report.stats["debts"] = {"total": total, "open": len(open_debts), "done": done}

    if not project.chapters:
        return
    last_order = max(c.order for c in project.chapters)
    if last_order < 4:
        return

    # 未回收的伏笔按埋设章节分桶，看是不是都堆在后面
    buckets = Counter()
    for d in open_debts:
        ch = project.chapter(d.planted) if d.planted else None
        if ch is not None:
            buckets[ch.order] += 1

    overdue = [d for d in open_debts
               if d.due and (c := project.chapter(d.due)) and c.order <= last_order]
    if overdue:
        report.add(
            "debt", "hard", "有的伏笔已经过期没回收",
            "、".join(f"{d.id}（计划 {d.due}）" for d in overdue[:5]),
        )

    if done == 0 and total >= 3 and last_order >= 8:
        report.add("debt", "soft", "一条伏笔都还没收",
                   f"已写 {last_order} 章，{total} 条伏笔全挂着")

    if len(open_debts) >= 8:
        report.add("debt", "soft", "摊开的线太多",
                   f"还有 {len(open_debts)} 条没回收，读者容易记不住")


def check_scene_repetition(project: Project, report: Report) -> None:
    """连续几章是不是都在同一个地方。"""
    seq = project.ordered()[-12:]
    if len(seq) < 3:
        return

    places: list[str] = []
    for ch in seq:
        loc = ""
        if ch.scenes:
            loc = (ch.scenes[0].location or "").strip()
        places.append(loc)

    run, best, best_from = 0, 0, 0
    prev = None
    for i, p in enumerate(places):
        if p and p == prev:
            run += 1
        else:
            run = 1
            prev = p
        if run > best:
            best, best_from = run, i - run + 1

    report.stats["scene_run"] = best
    if best >= 3 and places[best_from]:
        report.add(
            "scene", "soft", "连续几章都在同一个地方",
            f"「{places[best_from]}」连续出现在 {best} 章里（{seq[best_from].display} 起）",
        )


def check_length_rhythm(project: Project, report: Report) -> None:
    """章节长短是不是忽长忽短。"""
    words = [c.words for c in project.ordered() if c.words > 0]
    if len(words) < 5:
        return
    avg = sum(words) / len(words)
    report.stats["words"] = {"avg": round(avg), "min": min(words), "max": max(words)}

    tiny = [c for c in project.ordered() if 0 < c.words < avg * 0.4]
    if tiny:
        report.add(
            "length", "soft", "有特别短的章节",
            f"平均 {avg:.0f} 字，但 " + "、".join(f"{c.display}（{c.words}）" for c in tiny[:4])
            + " 明显偏短",
        )
    if max(words) > avg * 2.2:
        big = max(project.ordered(), key=lambda c: c.words)
        report.add("length", "soft", "有特别长的章节",
                   f"{big.display} {big.words} 字，是平均值的 {big.words/avg:.1f} 倍")


def diagnose(project: Project) -> Report:
    report = Report()
    check_dialogue_identity(project, report)
    check_debt_pacing(project, report)
    check_scene_repetition(project, report)
    check_length_rhythm(project, report)
    return report
