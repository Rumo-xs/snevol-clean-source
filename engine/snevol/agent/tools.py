"""Agent 的工具集。

这是「智能」的落点：模型不再是"把文字吐进正文框"，而是能自己查设定、
改角色卡、记伏笔、调卷摘要。每个工具都直接读写项目文件。
"""

from __future__ import annotations

import asyncio
from typing import Any, Callable

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from ..project import store
from . import kb_tools

MAX_READ_CHARS = 6000
# ⚠️ 不变式：MAX_READ_CHARS 必须小于 runner 回喂工具结果时的截断长度
# （runner.py 里 `result[:8000]`）。原来 Python 侧 6000 < 8000，是安全的；
# **Dart 侧曾经 6000 > 4000**，一章被切成「前 4000 字」，恰好切掉
# 「还有 N 字，用 offset 继续」那行 —— 模型看到断在半句话上的正文，
# 判断「章节坏了」，整章 replace 重写，越补越短（实测一章读 19 次写 9 次）。
# 改任一边都要同时看另一边：Dart 是 engine_dart/lib/src/tools.dart 的 maxReadChars。
TOOL_RESULT_CHARS = 8000
# 工具里调模型（目前只有 refresh_summary）不能无限等：上游卡住时
# 整个 Agent 步都停在那里，界面上看起来就是「卡住不动」。
TOOL_LLM_TIMEOUT = 180.0


def _schema(name: str, desc: str, props: dict[str, Any] | None = None,
            required: list[str] | None = None) -> dict[str, Any]:
    return {
        "type": "function",
        "function": {
            "name": name,
            "description": desc,
            "parameters": {
                "type": "object",
                "properties": props or {},
                "required": required or [],
            },
        },
    }


def _s(desc: str, enum: list[str] | None = None) -> dict[str, Any]:
    d: dict[str, Any] = {"type": "string", "description": desc}
    if enum:
        d["enum"] = enum
    return d


def _a(desc: str, item_type: str = "string") -> dict[str, Any]:
    return {"type": "array", "items": {"type": item_type}, "description": desc}


TOOLS: list[dict[str, Any]] = [
    _schema("get_setting", "读取项目全部设定：书名、前提、全书进展、角色卡、卷摘要、未回收伏笔、章节目录。开工前必须先调一次，不要凭空假设设定。"),
    _schema("list_outline", "列出所有章节：id、标题、字数、已有摘要。"),
    _schema("read_chapter", "读某一章正文。一章读不完时会写明「本次显示第 X–Y 字」和"
            "「还有 N 字，可用 offset=N 继续」—— 那是分页，不是章节坏了，"
            "用 offset 接着读，不要整章重写。",
            {"chapter_id": _s("章节 id，如 ch003"), "offset": {"type": "integer", "description": "从第几个字开始，默认 0"}},
            ["chapter_id"]),
    _schema("search_text", "在全书正文里搜关键词，返回命中的章节和上下文片段。",
            {"query": _s("要搜的词")}, ["query"]),
    _schema("write_chapter",
            "把正文写进某一章。三种 mode：\n"
            "• patch —— **改已有字句一律用这个**：old 逐字抄原文里要替换的那几句、"
            "new 写新文。只发两个片段，几十字就改完，一次往返直接落库。\n"
            "• append —— 追加到末尾（续写用）。\n"
            "• replace —— 整章覆盖。新文比原文短 40% 以上会被拒绝（防止「只写了一段却"
            "声称替换整章」把长章覆盖成短章）。\n"
            "写完不必再 read_chapter：回执带「开头/结尾」摘录和全章字数。",
            {"chapter_id": _s("章节 id"),
             "content": _s("正文内容，纯文本，不要带解释"),
             "mode": _s("patch / append / replace", ["patch", "append", "replace"]),
             "old": _s("仅 patch 用：要从原文里替换掉的片段，必须逐字复制且全章唯一"),
             "new": _s("仅 patch 用：替换成的新文字")},
            ["chapter_id"]),
    _schema("create_chapter", "新建一章，返回新章节 id。",
            {"title": _s("章节标题"), "volume": {"type": "integer", "description": "所属卷号，默认 1"}},
            ["title"]),
    _schema("update_character",
            "新建或更新角色卡。按名字匹配：已存在就更新，不存在就新建。",
            {"name": _s("角色名"),
             "role": _s("角色定位", ["主角", "配角", "反派", "龙套"]),
             "desc": _s("一句话人设：性格 + 说话方式 + 一个具体特征"),
             "voice": _s("声线锚点，可留空")},
            ["name"]),
    _schema("update_volume", "新建或更新卷的标题与摘要。卷摘要是长篇的分层关键。",
            {"index": {"type": "integer", "description": "第几卷，从 1 开始"},
             "title": _s("卷名"),
             "summary": _s("这一卷发生了什么，150 字以内")},
            ["index"]),
    _schema("add_debt", "记一笔伏笔。埋了就记，别忘了回收。",
            {"name": _s("伏笔内容，一句话"),
             "planted": _s("埋在哪一章的 id"),
             "due": _s("计划哪一章回收")},
            ["name"]),
    _schema("resolve_debt", "把某条伏笔标记为已回收。按名字或 id 匹配。",
            {"name": _s("伏笔内容或 id"), "chapter_id": _s("在哪一章回收的")},
            ["name"]),
    _schema("update_project", "修改全书前提、全书进展或书名。全书进展是滚动摘要，写完一卷就该更新。",
            {"premise": _s("一句话故事前提"),
             "logline": _s("到现在为止全书发生了什么，300 字以内"),
             "title": _s("书名")}),
    _schema("set_chapter_plan", "设置某章的视角、在场角色、要回收的伏笔。填了它，写这章时上下文才准确。",
            {"chapter_id": _s("章节 id"),
             "pov": _s("视角角色名"),
             "present": _a("在场角色名列表"),
             "debts": _a("本章要回收的伏笔 id 列表")},
            ["chapter_id"]),
    _schema("pet_act",
            "让屏幕右下角的桌宠做一个动作。她是你（<NICKNAME>）在屏幕上的身体。"
            "**这一轮只要你改过文件，收尾时调一次**，表示这段活干完了；"
            "只读、只回答、没动文件的一轮不要调。一轮最多一次。"
            "routine 可选：walk_over 走过去看你 / pace 踱两步 / spin_hop 转圈蹦一下 / "
            "peek 左右张望 / greet 蹦一下再转身 / cheer 原地开心。"
            "多个动作用英文逗号连起来（如 walk_over,cheer）会依次播完；"
            "只说话不做动作就留空。"
            "mood 可选：让她此刻的表情变成 calm/happy/content/reading/sleepy/sad/panic/glance。"
            "text 是她同时说的那句话，20 字以内，可留空。",
            {"routine": _s("动作名，多个用逗号分隔，可留空"),
             "text": _s("她说的那句话，可留空"),
             "mood": _s("她此刻的表情，可留空",
                        ["calm", "happy", "content", "reading", "sleepy",
                         "sad", "panic", "glance"])},
            []),
    _schema("refresh_summary", "重新生成某章的 80 字摘要。正文大改之后要调一次，否则后续上下文用的是旧摘要。",
            {"chapter_id": _s("章节 id")}, ["chapter_id"]),
] + kb_tools.SCHEMAS


_PET_ROUTINES = {"walk_over", "pace", "spin_hop", "peek", "greet", "cheer"}


# ---- 动作分级 ----
#
# read      永远放行
# write     改数据但可撤销（有快照），常规放行
# dangerous 不可逆或影响全局，必须显式授权

RISK: dict[str, str] = {
    "get_setting": "read",
    "list_outline": "read",
    "read_chapter": "read",
    "search_text": "read",
    "write_chapter": "write",
    "create_chapter": "write",
    "update_character": "write",
    "update_volume": "write",
    "update_project": "write",
    "add_debt": "write",
    "set_chapter_plan": "write",
    "refresh_summary": "write",
    "resolve_debt": "dangerous",     # 改账本状态，会掩盖未回收的伏笔
    # 桌宠动作不碰任何数据，只是演个动画 —— 按 read 放行。
    # 未知工具默认按 dangerous 处理，所以这里必须显式登记。
    "pet_act": "read",
}
RISK.update(kb_tools.RISK)


def risk_of(name: str, args: dict[str, Any] | None = None,
            project: Any = None) -> str:
    """判定一次调用的风险等级。未知工具按最危险处理。

    注意 replace 本身不代表危险 —— 写新章用的就是 replace。
    真正危险的是「覆盖一章已经写好的内容」，所以要看目标章节有没有字。
    """
    a = args or {}
    if name == "write_chapter" and a.get("mode") == "replace":
        cid = str(a.get("chapter_id") or "")
        if project is None or not cid:
            return "dangerous"       # 判断不了目标状态时按保守处理
        ch = project.chapter(cid)
        if ch is None:
            return "write"           # 章节不存在，等同于新建
        return "dangerous" if ch.words > 200 else "write"
    return RISK.get(name, "dangerous")


# ---- 执行 ----

def _fmt_setting(project: store.Project) -> str:
    parts = [f"# {project.title}", f"前提：{project.premise or '（未填）'}"]
    if project.logline:
        parts.append(f"全书进展：{project.logline}")

    if project.characters:
        parts.append("\n## 角色")
        for c in project.characters:
            parts.append(f"- {c.name}（{c.role or '未分类'}）：{c.desc or '无描述'}")
    else:
        parts.append("\n## 角色\n（还没有角色卡）")

    if project.volumes:
        parts.append("\n## 卷")
        for v in project.volumes:
            parts.append(f"- 第{v.index}卷 {v.display}：{v.summary or '（无摘要）'}")

    open_debts = project.open_debts()
    if open_debts:
        parts.append("\n## 未回收伏笔")
        for d in open_debts:
            parts.append(f"- [{d.id}] {d.name}（埋于 {d.planted or '?'}，计划 {d.due or '未定'}）")

    parts.append(f"\n## 章节（共 {len(project.chapters)} 章）")
    for ch in project.ordered():
        parts.append(f"- {ch.id} {ch.display} {ch.words}字" + (f"｜{ch.summary[:40]}" if ch.summary else "｜（无摘要）"))
    return "\n".join(parts)


def _find_chapter(project: store.Project, cid: str) -> store.Chapter | None:
    return project.chapter(cid) or next(
        (c for c in project.chapters if c.title == cid or c.display == cid), None
    )


def _find_character(project: store.Project, name: str) -> store.Character | None:
    return next((c for c in project.characters if c.name == name or c.id == name), None)


def _find_debt(project: store.Project, key: str) -> store.Debt | None:
    return next((d for d in project.debts if d.id == key or d.name == key), None)


def _invalidate_summary_if_big_change(store_: Any, pid: str, cid: str,
                                      before: str, after: str) -> None:
    """只在字数变化超过 25% 时作废摘要。

    原来每次写入都无条件 `set_summary("")` —— 改一句台词，整章摘要就没了，
    下一轮要重花一次 LLM 调用重算。摘要的价值是给后续章节当上下文，
    改几个字不影响它；只有整段增删才让它过期。
    """
    a = len(before.strip())
    if a == 0:
        return  # 原本是空章，没有可作废的摘要
    b = len(after.strip())
    if abs(a - b) <= a * 0.25:
        return
    store_.set_summary(pid, cid, "")


async def execute(project_id: str, name: str, args: dict[str, Any]) -> str:
    """执行一个工具。

    **不要在整段执行期间持有全局存储锁。** 原来是
    `with store.locked(): return await _execute(...)` —— 锁跨越了 await，
    而 refresh_summary 这类工具会在里面等一次模型调用（最长 600s）。
    那段时间里任何别的线程想写书（用户按保存、后台回落）都会卡在锁上，
    而且卡的是事件循环本身 —— 表现就是「对话在跑，编辑器点不动」。

    现在写操作一律走 store.transaction（它自己只在读改写那一小段里加锁），
    读操作本来就不需要锁。
    """
    return await _execute(project_id, name, args)


async def _execute(project_id: str, name: str, args: dict[str, Any]) -> str:
    project = store.get(project_id)
    if project is None:
        return "错误：项目不存在"

    try:
        handled = await kb_tools.execute(project_id, name, args)
        if handled is not None:
            return handled

        if name == "pet_act":
            raw = str(args.get("routine") or "").strip()
            parts = [p.strip() for p in raw.split(",") if p.strip()]
            bad = [p for p in parts if p not in _PET_ROUTINES]
            if bad:
                return (f"错误：未知动作 {bad}（可选：{'/'.join(sorted(_PET_ROUTINES))}）")
            mood = str(args.get("mood") or "").strip()
            if mood:
                from .. import character

                if not character.get().set_mood(mood):
                    return f"错误：未知表情 {mood}"
            if not parts and not str(args.get("text") or "").strip():
                return "错误：routine 和 text 至少要给一个"
            return f"已让她做了 {','.join(parts) or '（只说话）'}"

        if name == "get_setting":
            return _fmt_setting(project)

        if name == "list_outline":
            if not project.chapters:
                return "还没有章节"
            lines = [f"{c.id} {c.display} {c.words}字｜{c.summary[:50] or '（无摘要）'}"
                     for c in project.ordered()]
            return "\n".join(lines)

        if name == "read_chapter":
            ch = _find_chapter(project, str(args.get("chapter_id", "")))
            if ch is None:
                return f"错误：找不到章节 {args.get('chapter_id')}"
            text = store.read_chapter(project.id, ch.id)
            offset = int(args.get("offset") or 0)
            body = text[offset: offset + MAX_READ_CHARS]
            more = len(text) - offset - len(body)
            tail = f"\n…（还有 {more} 字，可用 offset={offset + len(body)} 继续）" if more > 0 else ""
            # 头部必须写清「本次显示了多少 / 总共多少」：模型判断章节是否完整
            # 全靠这一行。只写总字数时，模型会把「看到 3600 字」当成「全章 3600 字」。
            return (f"{ch.id} {ch.display}（全章 {len(text)} 字，"
                    f"本次显示第 {offset}–{offset + len(body)} 字）\n\n{body}{tail}")

        if name == "search_text":
            q = str(args.get("query", "")).strip()
            if not q:
                return "错误：query 为空"
            hits: list[str] = []
            for ch in project.ordered():
                text = store.read_chapter(project.id, ch.id)
                pos = text.find(q)
                while pos >= 0 and len(hits) < 12:
                    seg = text[max(0, pos - 40): pos + len(q) + 40].replace("\n", " ")
                    hits.append(f"[{ch.id} {ch.display}] …{seg}…")
                    pos = text.find(q, pos + len(q))
                if len(hits) >= 12:
                    break
            return "\n".join(hits) if hits else f"没有找到「{q}」"

        if name == "write_chapter":
            ch = _find_chapter(project, str(args.get("chapter_id", "")))
            if ch is None:
                return f"错误：找不到章节 {args.get('chapter_id')}"
            mode = str(args.get("mode") or "append").strip() or "append"
            old = store.read_chapter(project.id, ch.id)

            # ── mode=patch：只换掉一小段，正文不整体重发 ──
            # 以前只有 append / replace，改一句台词也得整章重发（一次 4000+ 字输出）。
            if mode == "patch":
                old_snip = str(args.get("old") or "")
                new_snip = str(args.get("new") or "")
                if not old_snip:
                    return "错误：patch 需要 old（要被替换的原文片段，逐字复制）"
                at = old.find(old_snip)
                if at < 0:
                    return ("错误：原文里找不到 old 片段。先用 read_chapter 取准原文"
                            "（注意全/半角标点），再逐字复制要替换的那几句。")
                if old.find(old_snip, at + 1) >= 0:
                    return ("错误：old 片段在原文里出现多次，patch 会改错位置。"
                            "请连带前后各一句，让它在全章里唯一。")
                nxt = old[:at] + new_snip + old[at + len(old_snip):]
                updated = store.write_chapter(project.id, ch.id, nxt)
                _invalidate_summary_if_big_change(store, project.id, ch.id, old, nxt)
                lo = max(0, at - 40)
                hi = min(len(nxt), at + len(new_snip) + 40)
                return (f"已 patch {updated.id} {updated.display}："
                        f"{len(old_snip)} 字 → {len(new_snip)} 字，全章 {updated.words} 字。\n"
                        f"改动处：…{nxt[lo:hi].replace(chr(10), ' ')}…")

            content = str(args.get("content") or "")
            if not content.strip():
                return "错误：content 为空"

            # ── mode=replace 的护栏：不许把长章覆盖成一小段 ──
            # 实测故障：模型读的时候被截断，以为自己拿全了章节，于是用 replace
            # 写「整章」只写出 1054 字，把 4643 字的章覆盖掉，之后越补越短。
            if mode == "replace":
                old_len = len(old.strip())
                new_len = len(content.strip())
                if old_len >= 600 and new_len < old_len * 0.6:
                    return (f"拒绝写入：本次 content 只有 {new_len} 字，而全章现有 {old_len} 字"
                            f" —— replace 会把整章覆盖成这么短，通常说明你只写了其中一段。\n"
                            f"→ 只想改其中一处：用 mode=patch（old 抄原文、new 写新文）；\n"
                            f"→ 想在末尾接着写：用 mode=append；\n"
                            f"→ 确实要整章重写：把全章写全（不少于 {old_len} 字）再调一次。")

            new = content if mode == "replace" else (old + ("\n\n" if old.strip() else "") + content)
            updated = store.write_chapter(project.id, ch.id, new)
            _invalidate_summary_if_big_change(store, project.id, ch.id, old, new)
            # 回执带首尾摘录：模型据此确认「写进去的对不对」，不必再 read_chapter。
            # 原先每写一次必跟一次读，单这一项就占一次 read 的 2600 字上下文。
            head = new if len(new) <= 80 else new[:80]
            tail = "" if len(new) <= 80 else new[-80:]
            return (f"已写入 {updated.id} {updated.display}，本次 {len(content)} 字，"
                    f"全章现有 {updated.words} 字。\n"
                    f"开头：{head.replace(chr(10), ' ')}"
                    + (f"\n结尾：{tail.replace(chr(10), ' ')}" if tail else ""))

        if name == "create_chapter":
            ch = store.add_chapter(project.id, str(args.get("title") or ""),
                                   int(args.get("volume") or 1))
            return f"已新建章节 {ch.id} {ch.display}"

        if name == "update_character":
            nm = str(args.get("name") or "").strip()
            if not nm:
                return "错误：name 为空"
            role = str(args.get("role") or "").strip()
            desc = str(args.get("desc") or "").strip()
            voice = str(args.get("voice") or "").strip()
            created = False
            with store.transaction(project_id) as p:
                existing = _find_character(p, nm)
                if existing is None:
                    cid = store.next_id([c.id for c in p.characters], "c")
                    p.characters.append(
                        store.Character(id=cid, name=nm, role=role or "配角",
                                        desc=desc, voice=voice)
                    )
                    created = True
                else:
                    if role:
                        existing.role = role
                    if desc:
                        existing.desc = desc
                    if voice:
                        existing.voice = voice
            return (f"已新建角色 {nm}（{role or '配角'}）" if created
                    else f"已更新角色 {nm}")

        if name == "update_volume":
            idx = int(args.get("index") or 1)
            with store.transaction(project_id) as p:
                vol = next((v for v in p.volumes if v.index == idx), None)
                if vol is None:
                    vol = store.Volume(index=idx)
                    p.volumes.append(vol)
                if args.get("title"):
                    vol.title = str(args["title"]).strip()
                if args.get("summary"):
                    vol.summary = str(args["summary"]).strip()
                p.volumes.sort(key=lambda v: v.index)
                label = vol.display
            return f"已更新第 {idx} 卷：{label}"

        if name == "add_debt":
            nm = str(args.get("name") or "").strip()
            if not nm:
                return "错误：name 为空"
            with store.transaction(project_id) as p:
                did = store.next_id([d.id for d in p.debts], "d", width=3)
                p.debts.append(store.Debt(
                    id=did, name=nm,
                    planted=str(args.get("planted") or ""),
                    due=str(args.get("due") or ""),
                ))
            return f"已记下伏笔 [{did}] {nm}，计划 {args.get('due') or '未定'} 回收"

        if name == "resolve_debt":
            key = str(args.get("name") or "")
            with store.transaction(project_id) as p:
                d = _find_debt(p, key)
                if d is None:
                    return f"错误：找不到伏笔 {args.get('name')}"
                d.resolved = str(args.get("chapter_id") or "done")
                did, dname = d.id, d.name
            return f"已回收伏笔 [{did}] {dname}"

        if name == "update_project":
            with store.transaction(project_id) as p:
                if args.get("title"):
                    p.title = str(args["title"]).strip()
                if args.get("premise"):
                    p.premise = str(args["premise"]).strip()
                if args.get("logline"):
                    p.logline = str(args["logline"]).strip()
            return "已更新全书设定"

        if name == "set_chapter_plan":
            cid_arg = str(args.get("chapter_id", ""))
            present_names = args.get("present") or []
            debts = [str(x) for x in (args.get("debts") or [])]
            with store.transaction(project_id) as p:
                ch = _find_chapter(p, cid_arg)
                if ch is None:
                    return f"错误：找不到章节 {args.get('chapter_id')}"
                pov_name = str(args.get("pov") or "").strip()
                if pov_name:
                    c = _find_character(p, pov_name)
                    if c:
                        ch.pov = c.id
                if present_names:
                    ids = [c.id for n in present_names
                           if (c := _find_character(p, str(n))) is not None]
                    ch.scenes = [store.Scene(id="s1", present=ids)]
                if debts:
                    ch.debts = debts
                chapter_id = ch.id
            return f"已更新 {chapter_id} 的章节计划"

        if name == "tts_status":
            from ..tts import service as tts_service

            cast = tts_service.ensure_cast(project.id)
            tools_state = tts_service.status()
            ff = tools_state.get("ffmpeg") or {}
            lines = [
                "有声化：可整章合成" if ff.get("ready") else "有声化：只能逐段合成（找不到 ffmpeg）",
                f"厂商：{cast.get('provider') or '未配置'} / {cast.get('model') or '（默认）'}",
                f"旁白：{(cast.get('narrator') or {}).get('voice') or '未分配'}",
            ]
            chars = cast.get("characters") or {}
            lines.append("角色：" + ("，".join(f"{k}→{v.get('voice')}" for k, v in chars.items())
                                    if chars else "还没有分配（可用 tts_cast auto）"))
            lines.append(f"章节共 {len(project.chapters)} 章；合成用 tts_synthesize，导出用 tts_export。")
            return "\n".join(lines)

        if name == "tts_cast":
            from ..tts import service as tts_service

            action = str(args.get("action") or "list")
            cast = tts_service.ensure_cast(project.id)
            if action == "list":
                rows = [f"旁白 → {(cast.get('narrator') or {}).get('voice')}"]
                for k, v in (cast.get("characters") or {}).items():
                    rows.append(f"{k} → {v.get('voice')}")
                return "\n".join(rows)
            if action == "set":
                who = str(args.get("character") or "").strip()
                voice = str(args.get("voice") or "").strip()
                if not who or not voice:
                    return "错误：set 需要 character 与 voice"
                speed = float(args.get("speed") or 1.0)
                cast.setdefault("characters", {})[who] = {
                    "voice": voice, "speed": max(0.5, min(2.0, speed)), "note": "",
                }
                from ..tts.voices import save_cast as _save
                _save(project.id, cast)
                return f"已把 {who} 的音色设为 {voice}"
            if action == "auto":
                provider = str(cast.get("provider") or "")
                model = str(cast.get("model") or "")
                from ..tts.voices import save_cast as _save, voices_for
                pool = [v for v in voices_for(provider, model) if v.get("voice")]
                cast["characters"] = {}
                tts_service._auto_assign(  # noqa: SLF001 - 同一模块内的分配规则
                    cast, project, pool,
                    avoid={(cast.get("narrator") or {}).get("voice", ""),
                           (cast.get("unknown") or {}).get("voice", "")},
                )
                _save(project.id, cast)
                return "已自动分配：" + "，".join(
                    f"{k}→{v.get('voice')}" for k, v in (cast.get("characters") or {}).items())
            return "错误：action 只能是 list / set / auto"

        if name == "tts_synthesize":
            from ..tts import service as tts_service

            cid = str(args.get("chapter_id") or "").strip()
            if not cid:
                ordered = project.ordered()
                cid = ordered[-1].id if ordered else ""
            if not cid:
                return "这本书还没有章节"
            result = tts_service.start_chapter(
                project.id, cid, force=bool(args.get("force")))
            if not result.get("ok"):
                return f"没有开始合成：{result.get('message') or result.get('code')}"
            return (f"已开始合成 {cid}（{result.get('total')} 段，约 {result.get('chars')} 字）。"
                    "后台继续，正文工具栏上能看到进度。")

        if name == "tts_export":
            from ..tts import service as tts_service

            scope = str(args.get("scope") or "chapter")
            fmt = str(args.get("format") or "mp3")
            if scope == "book":
                result = await tts_service.export_book(project.id, fmt)
            else:
                cid = str(args.get("chapter_id") or "").strip()
                if not cid:
                    return "错误：scope=chapter 需要 chapter_id"
                result = await tts_service.export_chapter(project.id, cid, fmt)
            if not result.get("ok"):
                return f"导出失败：{result.get('message')}"
            return f"已导出：{result.get('path')}"

        if name == "refresh_summary":
            ch = _find_chapter(project, str(args.get("chapter_id", "")))
            if ch is None:
                return f"错误：找不到章节 {args.get('chapter_id')}"
            text = store.read_chapter(project.id, ch.id)
            if len(text) < 80:
                return "章节内容太短，不需要摘要"
            prompt = ("把下面这一章压缩成不超过 80 字的摘要。只陈述发生了什么：谁做了什么、"
                      "局面变成了什么样。不要评价、不要续写。\n\n" + text[:6000])
            out, _u, _p, _m = await asyncio.wait_for(
                llm_router.complete(
                    CompletionRequest(messages=[Message.user(prompt)], task="chapter.summary",
                                      max_tokens=220, temperature=0.2, caps=["chat"],
                                      project_id=project.id)
                ),
                timeout=TOOL_LLM_TIMEOUT,
            )
            text = out.strip()
            if len(text) < 8:
                return (f"摘要生成失败：模型只返回了 {len(text)} 个字。"
                        "原摘要已保留；不要反复重试，换个模型或稍后再算。")
            store.set_summary(project.id, ch.id, text)
            return f"已更新 {ch.id} 摘要：{text[:60]}"

        return f"错误：未知工具 {name}"
    except Exception as exc:  # noqa: BLE001 - 工具错误要回喂给模型，不能中断循环
        return f"工具执行失败：{exc}"


ToolExecutor = Callable[[str, str, dict[str, Any]], str]
