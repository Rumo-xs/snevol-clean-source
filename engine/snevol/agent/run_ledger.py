"""一次运行的**任务台账**：给「一条指令」一个单元概念。

对应 Dart 侧 `engine_dart/lib/src/run_ledger.dart`，两边判据必须一致 ——
不然换个引擎就退回旧行为。

## 为什么需要它

runner 原来只有一个不断变长的 messages，**没有「单元」概念**：
它不知道「ch043 做完没有」，只能用「再读一遍确认」来获得安全感。

实测（Dart 侧同一套逻辑，`runs/20261114-175551.jsonl`）一条「给 3 章插入
肉戏」的指令跑了 67 轮 / 96 次工具调用，ch043 一章占 24 轮、整章覆盖 6 次，
三章成稿 17,787 字而主模型自己抄了 70,149 字。

## 约束从哪来

不是新发明的 —— `task_runner.py` / `task_runner.dart` 早就写明白了：

> 2 次是有意的：第一次带完整上下文写，第二次把「上一版哪里不合格」原样喂回去。
> 到第三次往往是上下文本身给错了，再烧 token 也只会得到另一个不合格的版本。
> 宁可标红让人看，也不要用「重试到通过」制造假成功。

那套约束只活在「写一本书」的长任务通道里。「改 3 章」在规模上属于任务级，
却掉进了无约束的即时指令通道 —— 这就是根因。

## 一头一尾：工作单 + 台账

光有「上限」只是限流，不是编排 —— 它只能挡住不该做的事，说不出该做什么。
所以两头都补：

- 开工前 :func:`stage_hint`：把「这次是 3 章、按什么顺序、每章只做两件事」
  摆到最前面。总量和顺序进上下文，才谈得上「逐章收口」。
- 跑到中途 :meth:`RunLedger.describe`：把「已经花在各章上的次数 + 还剩几章
  没动」按固定刻度推给它。前者管方向，后者管进度。
"""

from __future__ import annotations

import re
from typing import Any

#: 单章最多被整章覆盖几次。比 TaskRunner 的 2 宽一格：这里是人在屏幕前
#: 边看边说的即时通道，允许看完第一版再要一版；但第 4 次一定不是
#: 「再写一遍能好」，而是「判断标准没进上下文」。
MAX_CHAPTER_OVERWRITES = 3

#: 单章最多追加几次。
MAX_CHAPTER_APPENDS = 4

#: 连着读多少次还没落笔就该处理。
#:
#: 8 不是随手取的：3 次开始提醒（``read_nudge``），提醒过两轮（3 次、6 次）
#: 仍然一个字没写，说明它不是在找材料。
#:
#: **但它单独不能当判据** —— 「把 30 章通读一遍做总结」也是连着读、一个字不写。
#: 所以还要叠上 ``streak_hot_reads``：**在同一章上来回读**才是打转。
READ_STREAK_LIMIT = 8

#: 连续读的过程中，同一章最多被读几次 —— 打转的真正判据。
READ_STREAK_HOT = 3


def _norm(mode: str) -> str:
    m = (mode or "").strip()
    return m or "append"


def landed(receipt: str) -> bool:
    """工具回执是否表示「真的写进去了」。

    tools.py 的成功回执只有两种开头：`已写入 …` / `已 patch …`。
    """
    return receipt.startswith("已写入") or receipt.startswith("已 patch")


class RunLedger:
    def __init__(self) -> None:
        self.overwrites: dict[str, int] = {}
        self.appends: dict[str, int] = {}
        self.patches: dict[str, int] = {}
        self.touched: list[str] = []
        #: 连续读了几次、中间一个字都没写 —— 「打转」最直接的信号。
        self.read_streak = 0
        #: 当前这段连续读里，每一章各被读了几次。写一次就清空。
        #:
        #: 光看 read_streak 会误伤通读：把 30 章各读一遍也是「连着读、没写」。
        #: 真正的打转是**在同一章上来回读**（实测 ch043 一章 19 次）。
        self._streak_count: dict[str, int] = {}

    @property
    def streak_hot_reads(self) -> int:
        """当前这段连续读里，被读得最多的那一章读了几次。"""
        return max(self._streak_count.values(), default=0)

    @property
    def streak_hot_chapter(self) -> str:
        """被读得最多的那章的 id（给停止原因用）。"""
        best, n = "", 0
        for cid, v in self._streak_count.items():
            if v > n:
                best, n = cid, v
        return best

    def _touch(self, cid: str) -> None:
        if cid not in self.touched:
            self.touched.append(cid)

    def note_read(self, cid: str = "") -> None:
        """记一次真的读到了正文。

        被「同样的参数已经查过」挡回去的那些不记 —— 那一次没有新内容进上下文，
        算进去会把「连着读」的计数做假。
        """
        self.read_streak += 1
        if cid:
            self._streak_count[cid] = self._streak_count.get(cid, 0) + 1

    @property
    def read_nudge(self) -> str | None:
        """连着读到第 3 次（以及之后每 3 次）时挂一句提醒。

        取 3 而不是 2：翻页连着读两章是正常的（比如要先看上一章结尾），
        第 3 次还没有写，就已经不是在找材料了。
        """
        if self.read_streak < 3 or self.read_streak % 3 != 0:
            return None
        return (
            f"⚠️ 这是连着第 {self.read_streak} 次读、中间一个字都没写。"
            f"现在缺的不是材料，是决定 —— 要改就直接 mode=patch 指到具体那几句；"
            f"这一章已经不用再改了，就进入下一章。"
        )

    def allow_write(self, cid: str, mode: str) -> str | None:
        """落笔前的判定。返回 None 表示放行，否则是要回给模型的一段话。

        **只判定、不计数** —— 计数交给 :meth:`record_write`。早先把两件事
        揉在一起时，一次「被 replace 护栏挡回去」的尝试也占用了额度，
        真正落库的只有 2 次，第 3 次却被判「已经覆盖 3 次」。
        """
        m = _norm(mode)
        if m == "patch":
            return None  # 定点修补，成本几十字，永远放行

        if m == "replace":
            n = self.overwrites.get(cid, 0)
            if n >= MAX_CHAPTER_OVERWRITES:
                return (
                    f"停。{cid} 在本次运行里已经**整章覆盖 {n} 次**了，这是第 {n + 1} 次"
                    f" —— 不再执行。\n"
                    f"第三次以后还不对，几乎总是**判断标准没进上下文**，而不是"
                    f"「再写一版能好」：同一个输入重掷四次，得到的只是第四个不合格的"
                    f"版本，然后把这一章的字数来回覆盖，越写越乱。\n"
                    f"现在先别动笔，回去看一眼再决定，三条路任选：\n"
                    f"• 只差几处 → mode=patch（old 逐字抄那几句、new 写新文），"
                    f"它不计入上限；\n"
                    f"• 方向不对 → 用一句话说清「差的是节奏 / 落点 / 还是某段没到位」，"
                    f"再决定改哪一段；\n"
                    f"• 其实已经可以了 → 直接进入下一章。回执里的全章字数 + 首尾摘录"
                    f"就是写进去的证据，不必再读一遍确认。"
                )
            return None

        n = self.appends.get(cid, 0)
        if n >= MAX_CHAPTER_APPENDS:
            return (
                f"停。{cid} 在本次运行里已经追加 {n} 次了，这是第 {n + 1} 次 —— 不再执行。\n"
                f"一章续这么多次，通常不是「还没写完」，是**一开始没定目标长度**，"
                f"于是一段一段往上堆，每堆一次都要付一整套上下文。\n"
                f"要接着写，先回答一个问题：这一章打算写到多少字、还差哪一段？"
                f"回答清楚后用一次 append 补完差额；只想改已有段落用 mode=patch。"
            )
        return None

    def record_write(self, cid: str, mode: str, *, ok: bool = True) -> None:
        """记一次**真的落进正文**的写入。被护栏挡回的不占额度。"""
        if not ok or not cid:
            return
        self.read_streak = 0  # 动了笔就不再算「连着读」
        self._streak_count.clear()
        m = _norm(mode)
        self._touch(cid)
        if m == "patch":
            self.patches[cid] = self.patches.get(cid, 0) + 1
        elif m == "replace":
            self.overwrites[cid] = self.overwrites.get(cid, 0) + 1
        else:
            self.appends[cid] = self.appends.get(cid, 0) + 1

    def describe(self, *, step: int = 0, pending: list[str] | None = None) -> str:
        pending = pending or []
        # 只读过、一个字没写也要报 —— 那正是「打转」最常见的形态
        # （实测 96 次调用里 22 次是纯重读，一次都没落笔）。
        if not self.touched and not pending and self.read_streak < 3:
            return ""
        lines = [f"运行台账（第 {step} 步）"]
        for cid in self.touched:
            parts = []
            if self.overwrites.get(cid):
                parts.append(f"整章覆盖 {self.overwrites[cid]}")
            if self.appends.get(cid):
                parts.append(f"追加 {self.appends[cid]}")
            if self.patches.get(cid):
                parts.append(f"patch {self.patches[cid]}")
            cap = "，**已达覆盖上限**" if self.overwrites.get(cid, 0) >= MAX_CHAPTER_OVERWRITES else ""
            lines.append(f"- {cid}：{' / '.join(parts) or '只读过'}{cap}")
        for cid in pending:
            lines.append(f"- {cid}：还没动")
        if self.read_streak >= 3:
            hot = ""
            if self.streak_hot_reads >= READ_STREAK_HOT and self.streak_hot_chapter:
                hot = f"（其中 {self.streak_hot_chapter} 读了 {self.streak_hot_reads} 次）"
            lines.append(
                f"连着读 {self.read_streak} 次、中间一个字都没写{hot} —— "
                f"缺的不是材料，是决定。"
            )
        if pending:
            # 一章都还没动的时候别说「已经在动的章用 patch 收尾」——
            # 那会让它以为有进度，反而去找「正在动的那一章」。
            tail = ("按顺序一章一章做完，不要来回读。" if not self.touched
                    else "把力气花在没动的章上，已经在动的章用 patch 收尾，"
                         "不要再整章重掷。")
            lines.append(f"还剩 {len(pending)} 章没动。{tail}")
        return "\n".join(lines)

    def to_json(self) -> dict[str, Any]:
        return {
            "touched": list(self.touched),
            **{
                cid: {
                    "overwrites": self.overwrites.get(cid, 0),
                    "appends": self.appends.get(cid, 0),
                    "patches": self.patches.get(cid, 0),
                }
                for cid in self.touched
            },
        }


#: 「第43章 / 第43、70、76章 / 第43-45章」这一形态。
_SPAN = re.compile(r"第\s*([0-9][0-9\s、,，\-–—~～至到和及与]*)\s*章")
#: 「ch043 / CH-43」这一形态。
_CH = re.compile(r"ch\s*[-_]?\s*(\d{1,4})", re.IGNORECASE)
#: 范围符统一前的候选写法。
_RANGE = re.compile(r"[-–—~～至到]")


def chapters_in_instruction(chapters: Any, instruction: str) -> list[str]:
    """从指令里认出「这次要动哪几章」，按书里的顺序返回章节 id。

    只认明确写出来的两种形态：`ch043` / `CH-43`，以及 `第43章` /
    `第43、70、76章` / `第43-45章`。**认不出来就返回空** —— 空表示
    「这次不是按章派活」，台账照旧只报已经发生的事，不猜应该发生什么。

    为什么值得做这层解析：实测那条「3 章」的指令从头到尾没有任何一处告诉
    模型「三章里还剩两章没动」。工作单和台账投影都要靠这个集合。
    """
    text = (instruction or "").strip()
    items = list(chapters or [])
    if not text or not items:
        return []

    by_num: dict[int, str] = {}
    for c in items:
        cid = str(getattr(c, "id", "") or "")
        m = re.search(r"\d+", cid)
        if not m:
            continue
        try:
            n = int(m.group(0))
        except ValueError:
            continue
        by_num.setdefault(n, cid)
    if not by_num:
        return []

    found: set[str] = set()

    def take_num(n: int) -> None:
        cid = by_num.get(n)
        if cid:
            found.add(cid)

    def take_span(raw: str) -> None:
        body = _RANGE.sub("~", raw)
        for part in re.split(r"[^0-9~]+", body):
            if not part:
                continue
            bits = part.split("~")
            try:
                a = int(bits[0])
            except (ValueError, IndexError):
                continue
            b = a
            if len(bits) > 1:
                try:
                    b = int(bits[1])
                except ValueError:
                    b = a
            if b < a:
                take_num(a)
                continue
            # 一次最多展开 60 章：防一句「第1-9999章」把上下文撑爆
            for n in range(a, min(b, a + 59) + 1):
                take_num(n)

    for m in _SPAN.finditer(text):
        take_span(m.group(1) or "")
    for m in _CH.finditer(text):
        take_num(int(m.group(1)))

    return [str(getattr(c, "id", "") or "") for c in items
            if str(getattr(c, "id", "") or "") in found]


def stage_hint(chapters: list[str]) -> str:
    """开工前的**工作单**：动哪几章、按什么顺序、每章只做两件事。

    上限只能挡住不该做的事，说不出该做什么。工作单把**总量和顺序**写进
    上下文，中途的 :meth:`RunLedger.describe` 再把**已经花了多少**补上，
    一头一尾夹住，才叫编排。
    """
    # 单章不出工作单：那是一句话就能说完的即时活，多一段反而稀释真正的指令。
    if len(chapters) < 2:
        return ""
    return (
        f"【工作单】这次涉及 {len(chapters)} 章：{' → '.join(chapters)}。\n"
        f"按这个顺序做，一章做完再动下一章。每章只有两种动作：\n"
        f"• 只差几处 → mode=patch 指到具体那几句，一次往返直接落库；\n"
        f"• 整章重写 → 只传 brief 交给写作模型，一章最多重写一次。\n"
        f"要新写 / 续写好几章时，把各章 brief 一次凑齐用 write_chapters 发出去 —— "
        f"它并发出稿，主模型只走一轮。\n"
        f"落库后不用再读回来确认 —— 回执里有全章字数和首尾摘录。"
        f"一章收口就进下一章，全部做完直接给结论。"
    )
