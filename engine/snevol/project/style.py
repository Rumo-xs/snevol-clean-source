"""文风档案：把一本书的写法量化下来，下一本可以直接继承。

测的不是"好不好"，是"长什么样"：句子多长、对话占多少、段落怎么断、
哪些词反复出现。Writer 拿到这组数字，比拿到"文笔细腻"这种形容词有用得多。
"""

from __future__ import annotations

import json
import re
import time
from collections import Counter
from dataclasses import asdict, dataclass, field
from pathlib import Path

from .store import Project

PROFILE_DIR = Path(__file__).resolve().parent.parent.parent.parent / ".runtime" / "profiles"

_SENT_SPLIT = re.compile(r"[。！？；…]+|\n{2,}")
_DIALOG = re.compile(r"^\s*[“\"「『]")
_STOP = set("的了是在我他她它们这那有没就都很也再要不或者着些一个和与对把被从到为以之其所而及等")


@dataclass
class StyleProfile:
    name: str = ""
    chars: int = 0                    # 统计样本字数
    sentences: int = 0
    avg_sentence: float = 0.0         # 平均句长（字）
    short_ratio: float = 0.0          # 15 字以内的句子占比
    long_ratio: float = 0.0           # 40 字以上的句子占比
    dialogue_ratio: float = 0.0       # 对话段占比
    avg_paragraph: float = 0.0        # 平均段长（字）
    phrases: list[str] = field(default_factory=list)   # 口癖：与人物无关的高频短语
    tics: list[str] = field(default_factory=list)      # 句式模板：「林知夏站」这类，应当避免
    created: float = 0.0

    def prompt_block(self) -> str:
        """给 Writer 的文风锚点。用数字，不用形容词。"""
        # 12 句（约 180 字）就够看出句长和对话比例，不必等到 20 句
        if self.sentences < 12:
            return ""
        bits = [
            f"平均句长 {self.avg_sentence:.0f} 字",
            f"短句（15 字内）占 {self.short_ratio:.0%}",
        ]
        if self.long_ratio > 0.05:
            bits.append(f"长句（40 字以上）占 {self.long_ratio:.0%}")
        bits.append(f"对话段占 {self.dialogue_ratio:.0%}")
        bits.append(f"平均段长 {self.avg_paragraph:.0f} 字")
        line = "、".join(bits)
        if self.phrases:
            line += f"。口癖：{'、'.join(self.phrases[:5])}（保留）"
        if self.tics:
            line += (f"。**避免这些句式模板：{'、'.join(self.tics[:6])}**"
                     f"——它们在这本书里被用滥了，换别的写法")
        return f"【文风锚点】{line}。照着这个手感写，不要突然变文雅或变简陋。"


_VERBS = "站说看走坐笑问想觉低抬转点摇捏握推拉开关拿放"


def analyze(texts: list[str], name: str = "",
            character_names: list[str] | None = None) -> StyleProfile:
    joined = "\n".join(t for t in texts if t)
    if not joined.strip():
        return StyleProfile(name=name)

    # 句子
    raw_sents = [s.strip() for s in _SENT_SPLIT.split(joined) if s.strip()]
    sent_lens = [len(s) for s in raw_sents if len(s) >= 2]
    # 段落
    paras = [p.strip() for p in joined.split("\n") if p.strip()]
    para_lens = [len(p) for p in paras]
    # 对话
    dialog = sum(1 for p in paras if _DIALOG.match(p))

    # 高频四字短语（简单滑窗，过滤停用词）
    grams: Counter[str] = Counter()
    for seg in re.findall(r"[\u4e00-\u9fa5]{4,}", joined):
        for i in range(len(seg) - 3):
            g = seg[i:i + 4]
            if not any(ch in _STOP for ch in g):
                grams[g] += 1
    # 高频短语分成两类：
    #   tics   —— 「名字+单字动词」这种句式模板，是 AI 的惰性写法，要提醒避开
    #   phrases —— 其余，才是真正的口癖，可以保留
    names = [n for n in (character_names or []) if len(n) >= 2]
    tics: list[str] = []
    phrases: list[str] = []
    for w, c in grams.most_common(60):
        if c < 4:
            continue
        is_tic = any(w.startswith(n) and len(w) - len(n) == 1 and w[-1] in _VERBS
                     for n in names)
        if is_tic:
            if len(tics) < 8:
                tics.append(w)
        elif len(phrases) < 8:
            phrases.append(w)

    return StyleProfile(
        name=name or "未命名",
        chars=len(re.sub(r"\s", "", joined)),
        sentences=len(sent_lens),
        avg_sentence=(sum(sent_lens) / len(sent_lens)) if sent_lens else 0.0,
        short_ratio=(sum(1 for x in sent_lens if x <= 15) / len(sent_lens)) if sent_lens else 0.0,
        long_ratio=(sum(1 for x in sent_lens if x >= 40) / len(sent_lens)) if sent_lens else 0.0,
        dialogue_ratio=(dialog / len(paras)) if paras else 0.0,
        avg_paragraph=(sum(para_lens) / len(para_lens)) if para_lens else 0.0,
        phrases=phrases,
        tics=tics,
        created=time.time(),
    )


def analyze_project(project: Project, limit_chapters: int = 40) -> StyleProfile:
    from . import store

    texts = []
    for ch in project.ordered()[-limit_chapters:]:
        text = store.read_chapter(project.id, ch.id)
        if len(text) > 200:
            texts.append(text)
    return analyze(texts, project.title, [c.name for c in project.characters])


def save(profile: StyleProfile) -> Path:
    PROFILE_DIR.mkdir(parents=True, exist_ok=True)
    safe = re.sub(r"[^\w\u4e00-\u9fa5-]", "_", profile.name)[:40] or "profile"
    path = PROFILE_DIR / f"{safe}.json"
    path.write_text(json.dumps(asdict(profile), ensure_ascii=False, indent=2),
                    encoding="utf-8")
    return path


def load(name: str) -> StyleProfile | None:
    safe = re.sub(r"[^\w\u4e00-\u9fa5-]", "_", name)[:40]
    path = PROFILE_DIR / f"{safe}.json"
    if not path.exists():
        return None
    try:
        return StyleProfile(**json.loads(path.read_text(encoding="utf-8")))
    except (json.JSONDecodeError, TypeError):
        return None


def all_profiles() -> list[dict]:
    if not PROFILE_DIR.exists():
        return []
    out = []
    for f in sorted(PROFILE_DIR.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True):
        try:
            d = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        out.append({
            "name": d.get("name", f.stem),
            "chars": d.get("chars", 0),
            "avg_sentence": d.get("avg_sentence", 0),
            "short_ratio": d.get("short_ratio", 0),
            "dialogue_ratio": d.get("dialogue_ratio", 0),
        })
    return out


def resolve(project: Project) -> StyleProfile | None:
    """项目绑定了风格档案就取它，否则用它自己的名字找。"""
    if project.style_profile:
        got = load(project.style_profile)
        if got is not None:
            return got
    return load(project.title)
