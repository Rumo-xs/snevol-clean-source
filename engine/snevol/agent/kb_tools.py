"""Agent 的知识库 / 技能工具。

单独一个文件，不塞进 tools.py：项目正文工具已经 300 多行，再混进两类资源工具，
改一次就要通读整份。这里只做"读"，不提供写工具 —— 资料与规范由用户在界面上管，
让模型自己往知识库里写，等于把事实源交给它编。
"""

from __future__ import annotations

from typing import Any

from ..knowledge import index as kb_index
from ..knowledge import store as kb_store
from ..project import store
from ..skills import prompt as skill_prompt
from ..skills import store as sk_store
from ..skills.frontmatter import SkillError

MAX_HIT_CHARS = 700
MAX_READ_CHARS = 6000


def _s(desc: str, enum: list[str] | None = None) -> dict[str, Any]:
    d: dict[str, Any] = {"type": "string", "description": desc}
    if enum:
        d["enum"] = enum
    return d


SCHEMAS: list[dict[str, Any]] = [
    {
        "type": "function",
        "function": {
            "name": "search_knowledge",
            "description": (
                "在项目知识库里检索用户导入的设定资料、人物小传、世界观与参考书。"
                "写正文前核对专名、年代、地理、组织规矩时先查这里，不要凭空编。"
                "返回命中片段与出处（《资料名》·小节）。"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "query": _s("检索词：专名、地点、事件，多个词用空格分开"),
                    "top_k": {"type": "integer", "description": "返回几段，默认 5，最多 10"},
                },
                "required": ["query"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "read_knowledge",
            "description": "按 id 读一篇知识库资料的原文。长文会截断，用 offset 继续读。",
            "parameters": {
                "type": "object",
                "properties": {
                    "doc_id": _s("资料 id，如 k001；也可传标题"),
                    "offset": {"type": "integer", "description": "从第几个字开始，默认 0"},
                },
                "required": ["doc_id"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "write_knowledge",
            "description": (
                "把整理好的设定写进**本项目**的知识库（只影响当前这本书，不会串到别的书）。"
                "适用：把散落在对话或章节里的设定沉淀成资料、给自己之前写过的条目补一段。"
                "只能新建或修改由 AI 整理（source=agent）的资料；用户手写/导入的资料一律拒绝，"
                "需要合并时另起一篇并在标题里注明。"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "title": _s("资料标题，一本书内用来定位同一篇"),
                    "content": _s("正文，Markdown 可；标题会作为分块边界"),
                    "doc_id": _s("要更新的资料 id（可选，如 k003）"),
                    "mode": _s("更新已有资料时：replace 覆盖 / append 追加", ["replace", "append"]),
                    "scope": _s("作用域", ["global", "volume", "chapter", "character"]),
                    "scope_ref": _s("scope 对应的范围：卷号 / 章节 id / 角色 id"),
                    "tags": {"type": "array", "items": {"type": "string"},
                             "description": "标签，便于筛选"},
                },
                "required": ["title", "content"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "manage_knowledge_groups",
            "description": (
                "管理知识库的分组（界面上那些可折叠的组）。"
                "action=list 看现有分组和每组篇数；create 建一个空组；"
                "assign 把若干资料放进某个组（group 传空串 = 退回未分组）；"
                "rename 改组名（组内资料一起改）；delete 解散分组（资料不删，只退回未分组）。"
                "只动归类，不碰资料内容，所以不受 write_knowledge 那条「不许改用户资料」的约束。"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "action": _s("list / create / assign / rename / delete"),
                    "name": _s("分组名（create / rename / delete 用）"),
                    "new_name": _s("改名后的新名字（rename 用）"),
                    "ids": {"type": "array", "items": {"type": "string"},
                            "description": "要指派的资料 id 列表（assign 用）"},
                    "group": _s("目标分组（assign 用；空串 = 退回未分组）"),
                },
                "required": ["action"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_knowledge",
            "description": "列出知识库里全部资料：id、标题、作用域、字数、是否常驻。查不到东西时先看这里。",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_skills",
            "description": "列出本项目装载的技能包（写作规范）：name、slug、描述、是否自动加载。",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "load_skill",
            "description": (
                "读一个技能包的 SKILL.md 全文（写作规范正文）。动笔前若涉及文风、"
                "句式、对白、去 AI 味，先加载对应技能，不要凭印象写。"
            ),
            "parameters": {
                "type": "object",
                "properties": {"name": _s("技能 slug 或名称，如 novel-writing-skill")},
                "required": ["name"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "read_skill_file",
            "description": "读技能包里的附件（如 reference/05-sentence-craft.md）。路径来自技能正文里的引用。",
            "parameters": {
                "type": "object",
                "properties": {
                    "name": _s("技能 slug 或名称"),
                    "path": _s("相对技能目录的文件路径，如 reference/05-sentence-craft.md"),
                },
                "required": ["name", "path"],
            },
        },
    },
]

RISK: dict[str, str] = {
    "write_knowledge": "write",   # 只能动 AI 自己整理的条目，用户资料在 execute 里硬拒
    # 分组只改归类、不改内容 —— 用户可以接受自己的资料被"放进某个组"，
    # 但绝不接受正文被模型重写。两者风险等级不同，所以单独放行。
    "manage_knowledge_groups": "write",
    "search_knowledge": "read",
    "read_knowledge": "read",
    "list_knowledge": "read",
    "list_skills": "read",
    "load_skill": "read",
    "read_skill_file": "read",
}


MAX_WRITE_CHARS = 100_000


def _write_knowledge(pid: str, args: dict[str, Any]) -> str:
    """写入本项目知识库。

    硬规矩：用户手写/导入的资料（source 不是 agent）一律不动。理由很实在 ——
    知识库是"依据"，AI 改依据等于自己给自己发证据。AI 只能建/改自己的条目，
    用户要合并就自己在界面上做，或者在正文里点名要它另起一篇。
    """
    title = str(args.get("title") or "").strip()[:120]
    content = str(args.get("content") or "").strip()
    if not title:
        return "错误：title 为空"
    if not content:
        return "错误：content 为空"
    if len(content) > MAX_WRITE_CHARS:
        return f"错误：一次最多写 {MAX_WRITE_CHARS} 字，请拆成几篇"

    doc_id = str(args.get("doc_id") or "").strip()
    target = kb_store.get_doc(pid, doc_id) if doc_id else None
    if target is None:
        target = next((d for d in kb_store.list_docs(pid) if d.title == title), None)

    if target is not None and target.source != "agent":
        return (f"拒绝：资料《{target.title}》（id={target.id}）是用户手写或导入的，"
                "不能由 AI 改写。请用另一个标题新建一篇自己的整理，"
                "并在正文里注明它补充的是哪一篇。")

    if target is not None:
        mode = str(args.get("mode") or "replace")
        if mode == "append":
            body = kb_store.read_text(pid, target.id).rstrip()
            content = (body + "\n\n" + content).strip()
        patch: dict[str, Any] = {
            "title": title,
            "content": content,
            "scope": args.get("scope") or target.scope,
            "tags": args.get("tags") if args.get("tags") is not None else target.tags,
        }
        if args.get("scope_ref") is not None:
            patch["scope_ref"] = str(args.get("scope_ref"))
        try:
            doc = kb_store.update_doc(pid, target.id, patch)
        except (KeyError, ValueError) as exc:
            return f"错误：{exc}"
        kb_index.invalidate(pid)
        return (f"已更新知识库资料《{doc.title}》（id={doc.id}，"
                f"{doc.chars} 字 / {doc.chunks} 块，AI 整理）")

    try:
        doc = kb_store.create_text(
            pid,
            title=title,
            content=content,
            kind="doc",
            scope=str(args.get("scope") or "global"),
            scope_ref=str(args.get("scope_ref") or ""),
            tags=[str(t) for t in (args.get("tags") or [])],
            source="agent",
            note="AI 写入",
        )
    except ValueError as exc:
        return f"错误：{exc}"

    # create_text 会按内容指纹去重：撞上用户已有的一篇时不能谎报"已写入"
    if doc.source != "agent":
        return (f"未新建：知识库里已有一篇内容完全相同的资料《{doc.title}》"
                f"（id={doc.id}，用户手写/导入）。需要补充就换个标题另起一篇。")

    kb_index.invalidate(pid)
    return (f"已写入知识库《{doc.title}》（id={doc.id}，"
            f"{doc.chars} 字 / {doc.chunks} 块，AI 整理）；正文里会标注来源，供之后检索。")


def _manage_groups(pid: str, args: dict[str, Any]) -> str:
    """分组的增删改派。只动归类，不碰正文 —— 所以不套用 write_knowledge 的硬拒。"""
    action = str(args.get("action") or "").strip().lower()
    docs = kb_store.list_docs(pid)

    if action in ("", "list"):
        counts: dict[str, int] = {}
        for d in docs:
            if d.group:
                counts[d.group] = counts.get(d.group, 0) + 1
        names = list(kb_store.group_list(pid))
        for g in counts:
            if g not in names:
                names.append(g)
        if not names:
            return f"还没有分组。知识库 {len(docs)} 篇，全部未分组。"
        lines = [f"知识库分组（{len(names)} 组 / {len(docs)} 篇）："]
        for g in names:
            ids = [d.id for d in docs if d.group == g]
            lines.append(f"- {g}｜{len(ids)} 篇" +
                         ("（空组）" if not ids else "：" + " ".join(ids)))
        loose = sum(1 for d in docs if not d.group)
        if loose:
            lines.append(f"未分组：{loose} 篇")
        return "\n".join(lines)

    if action == "create":
        name = str(args.get("name") or "").strip()
        if not name:
            return "错误：name 为空"
        existed = name in kb_store.group_list(pid)
        names = kb_store.create_group(pid, name)
        return (f"分组「{name}」已经存在。" if existed
                else f"已建分组「{name}」，现在共 {len(names)} 个组。")

    if action == "assign":
        ids = [str(i) for i in (args.get("ids") or [])]
        if not ids:
            return "错误：ids 为空"
        target = str(args.get("group") or "").strip()
        moved = kb_store.assign_group(pid, ids, target)
        if moved == 0:
            return "没有资料被移动（id 可能不存在，或者本来就在这个组）。"
        return f"已把 {moved} 篇资料移到「{target or '未分组'}」。"

    if action == "rename":
        name = str(args.get("name") or "").strip()
        new_name = str(args.get("new_name") or "").strip()
        if not name or not new_name:
            return "错误：name 与 new_name 都不能为空"
        moved = kb_store.rename_group(pid, name, new_name)
        if moved == 0:
            return f"分组「{name}」不存在或里面没有资料，没有改动。"
        return f"分组「{name}」已改名「{new_name}」，{moved} 篇跟着走。"

    if action == "delete":
        name = str(args.get("name") or "").strip()
        if not name:
            return "错误：name 为空"
        moved = kb_store.dissolve_group(pid, name)
        return f"已解散分组「{name}」，{moved} 篇资料退回未分组（资料一篇都没删）。"

    return f"错误：不认识的 action「{action}」，可用 list / create / assign / rename / delete"


def _find_skill(pid: str, key: str):
    key = (key or "").strip()
    items = sk_store.list_skills(pid)
    return next((s for s in items if s.slug == key or s.name == key), None)


async def execute(project_id: str, name: str, args: dict[str, Any]) -> str | None:
    """返回 None 表示不是本模块的工具。"""
    if name not in RISK:
        return None

    project = store.get(project_id)
    if project is None:
        return "错误：项目不存在"

    if name == "write_knowledge":
        return _write_knowledge(project_id, args)

    if name == "manage_knowledge_groups":
        return _manage_groups(project_id, args)

    if name == "list_knowledge":
        docs = kb_store.list_docs(project_id)
        if not docs:
            return "知识库是空的。用户还没有导入任何资料。"
        lines = [f"共 {len(docs)} 篇："]
        for d in docs:
            flags = []
            if not d.enabled:
                flags.append("停用")
            if d.always:
                flags.append("常驻")
            tail = f"｜{'/'.join(flags)}" if flags else ""
            grp = f"｜组：{d.group}" if d.group else ""
            lines.append(f"- [{d.id}] {d.title}｜{d.scope}:{d.scope_ref or '-'}｜"
                         f"{d.chars}字/{d.chunks}块｜{d.kind}{grp}{tail}")
        return "\n".join(lines)

    if name == "search_knowledge":
        query = str(args.get("query") or "").strip()
        if not query:
            return "错误：query 为空"
        top_k = min(max(int(args.get("top_k") or 5), 1), 10)
        hits = kb_index.search(project_id, query, top_k=top_k, per_doc=2,
                               include_disabled=False)
        if not hits:
            return f"知识库里没有找到「{query}」。可以先用 list_knowledge 看有哪些资料。"
        out = [f"命中 {len(hits)} 段（《资料名》·小节 是出处）："]
        for h in hits:
            body = h.text.strip()
            if len(body) > MAX_HIT_CHARS:
                body = body[:MAX_HIT_CHARS] + "…"
            out.append(f"{h.label}｜相关度 {h.score:.2f}\n{body}")
        return "\n\n".join(out)

    if name == "read_knowledge":
        key = str(args.get("doc_id") or "").strip()
        doc = kb_store.get_doc(project_id, key) or next(
            (d for d in kb_store.list_docs(project_id) if d.title == key), None)
        if doc is None:
            return f"错误：找不到资料 {key}"
        body = kb_store.read_text(project_id, doc.id)
        offset = max(int(args.get("offset") or 0), 0)
        piece = body[offset: offset + MAX_READ_CHARS]
        more = len(body) - offset - len(piece)
        tail = f"\n…（还有 {more} 字，用 offset={offset + len(piece)} 继续）" if more > 0 else ""
        return (f"《{doc.title}》（{doc.chars}字，作用域 {doc.scope}:{doc.scope_ref or '-'}）\n\n"
                f"{piece}{tail}")

    if name == "list_skills":
        items = sk_store.list_skills(project_id)
        if not items:
            return "本项目还没有装载技能包。"
        lines = [f"共 {len(items)} 个："]
        for s in items:
            label = s.name if s.name == s.slug else f"{s.name}（{s.slug}）"
            lines.append(
                f"- {label}｜{'启用' if s.enabled else '停用'}"
                f"｜{'自动加载' if s.auto_load else '按需'}｜{s.chars}字正文"
                f"｜{s.description[:120]}"
            )
        return "\n".join(lines)

    if name == "load_skill":
        meta = _find_skill(project_id, str(args.get("name") or ""))
        if meta is None:
            return f"错误：没有这个技能包 {args.get('name')}，先调 list_skills"
        if not meta.enabled:
            return f"技能 {meta.name} 当前停用，用户没有启用它。"
        _fm, body = sk_store.body(project_id, meta.slug)
        if not body.strip():
            return f"技能 {meta.name} 没有正文。"
        head = (f"《{meta.name}》v{meta.version or '-'}，{meta.chars} 字正文。"
                f"附件目录里还有 reference/ 分册，需要时用 read_skill_file 读。\n\n")
        return head + body[:12000] + ("\n…（已截断）" if len(body) > 12000 else "")

    if name == "read_skill_file":
        meta = _find_skill(project_id, str(args.get("name") or ""))
        if meta is None:
            return f"错误：没有这个技能包 {args.get('name')}"
        try:
            return sk_store.read_file(project_id, meta.slug, str(args.get("path") or ""))
        except SkillError as exc:
            return f"错误：{exc}"

    return None


def status(project_id: str) -> str:
    """给 agent 的项目概况补一行资源状态。"""
    kb = kb_store.stats(project_id)
    sk = skill_prompt.stats(project_id)
    return f"知识库：{kb['docs']} 篇 / {kb['chunks']} 块；技能包：{sk['enabled']} 个启用"
