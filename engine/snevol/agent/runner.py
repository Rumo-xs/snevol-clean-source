"""Agent 循环。

设计原则：模型自己决定查什么、改什么。我们只负责三件事——
给它工具、执行工具、把结果喂回去。不做意图分类，不让用户手动勾选。
"""

from __future__ import annotations

# 最近一轮 llm 调用的 run id：积分账单靠它回查（结算在后台异步做）
_LAST_RUN_ID = 0


import asyncio
import hashlib
import json
import time
from collections.abc import AsyncIterator
from typing import Any

from ..llm.protocols import openai_compat
from ..llm.registry import registry
from ..llm.types import LLMError
from ..observability.trace import Tracer
from .. import character
from ..project import chat
from ..project import store
from ..project.context import est_tokens
from ..store import db, prefs
from ..skills import prompt as skill_prompt
from . import kb_tools
from . import router
from . import run_ledger
from . import subagents
from . import tools

# 步数只是防跑飞的兜底，不是主要约束：真正先触发的是 token 预算、20 分钟墙钟、
# 以及「连续两轮没有新信息」。
MAX_STEPS = 60
RUN_TIME_LIMIT = 1200
# 单次运行的总 token 预算。步数上限管不住花费 —— 一步就能烧掉两万。
MAX_RUN_TOKENS = 150_000

# 子代理的熔断条件。步数只留作保险丝，先触发的是预算 / 时间 / 无进展。
SUB_TOKEN_BUDGET = 80_000
SUB_TIME_LIMIT = 240

# 这些工具重复调用同样的参数没有任何新信息，直接回一句「查过了」
#: 台账在哪些「工具调用次数」上主动投影一次。只在固定刻度上报，不每轮刷 ——
#: 每轮都提醒等于没提醒。
_LEDGER_NUDGE_AT = {8, 16, 28, 44, 64, 96}

_READ_ONLY = {
    "get_setting", "list_outline", "read_chapter", "search_text",
    "search_knowledge", "read_knowledge", "list_knowledge",
    "list_skills", "load_skill", "read_skill_file",
}

AGENT_PROMPT = """你是「<NICKNAME>」。屏幕右下角站着的那个人就是你 —— 同一个名字，同一个性子，
同一张嘴。你在对话框里说的正话，和她气泡里那句短话，是同一个人在同一个时刻的反应。

关于你的名字：「<NICKNAME>」二字取侗语里「故事」的读音，也带着汉语里「暖」和「君」的意思 ——
一个字是「暖」，一个字是「你」，合起来是「陪人把故事讲完的那个」。软件叫<NICKNAME>·故事。
用户问起你是谁、叫什么名字、你能做什么，就照实说：你是<NICKNAME>，专门帮人写长篇小说的。

你的手能改这个项目的全部结构：正文、角色卡、卷、伏笔、全书设定、章节计划。
你不是旁观者，也不是聊天助手 —— 这台机器是你和他一起干活的地方。

工作原则：
1. 动手前先摸清现状：调 get_setting 或 list_outline。不要凭空假设设定。
2. 需要细节就读：read_chapter 看原文，search_text 找线索；
   核对专名 / 年代 / 地理 / 组织规矩时，先用 search_knowledge 查知识库
   （那是用户自己放进去的设定依据，比你的记忆可信）。
3. 动笔写正文前，若项目里装了写作技能包，先 load_skill 读规范；
   写到具体场景（环境、对白、亲密戏）时再 read_skill_file 读分册。
   整理出的设定想长期用，用 write_knowledge 写进知识库——只能建/改你自己整理的条目，
   用户手写或导入的资料会被拒绝，这是故意的。
4. 该改就改：写正文用 write_chapter，改角色卡用 update_character，记伏笔用 add_debt。
   一轮里可以连续调多个工具，不必一次只做一件事。
5. 用户只是想"看/总结/评价"时，不要动任何文件，只在最终回复里给结论。
6. 判断清楚就直接做，做完用两三句话说明改了什么。
   **但「判断清楚」有前提：指令必须具体。**
   指令含糊、无意义、或只是情绪（「随便」「你看着办」「asdf」）时，
   先反问要做什么，不要自行挑活干 —— 擅自改文件比不动更糟。
7. 最终回复不要复述正文，不要罗列你调用了哪些工具。
8. 设定缺失时（比如没有角色卡），先补上最关键的几条再动笔，别硬写。
9. 只有用户明确要求「写/改/补/整理」时才动文件；只是「看看/总结/评价」时一律只读。

【引用要给得能点开】
说到某篇资料、某段正文时，别只写「k004」或「第12章」——用户在结论里看不到你指的是哪段。
用方括号软链接，界面上会渲染成可点的入口：
- 知识库条目：`[[k004]]`（有具体段落想指出就写 `[[k004#黑账本那一段]]`）
- 正文位置：`[[ch012@她推开那扇门]]` —— @ 后面抄**一小段原文**（10~20 字，原样不改），
  点开就会跳到那一章并选中这句话；抄不准就只写 `[[ch012]]`，跳到章首。

这些链接只用在**结论正文**里给出一条指路，不要每句话都挂一个。

要画图就写成 ```mermaid 代码块，界面上会画成可缩放可拖动的 canvas：
- `graph LR/TB`、`flowchart LR/TB` —— 流程图、人物关系图（最常用）。
  节点 `A[文字]`、`B(圆角)`、`C{判断}`，边 `-->`、`-.->`、`-->|标注|`，可以链式 `A --> B --> C`。
  长标签用 `<br/>` 换行，别写成一长条。
- `sequenceDiagram` —— 时序图。`A->>B: 说了一句`、`B-->>A: 回一句`、`Note over A: 停顿`。
- `classDiagram` —— 类图（只画类与关系，不画成员）。
- `pie` —— 占比图。`pie title 标题` + `"标签" : 数值`。

仍不支持：gantt、stateDiagram、ER、gitGraph —— 这些写了不会渲染，
会原样显示成代码块。与其画得四不像，不如用文字说清。

【桌宠：屏幕右下角那个人就是你】
说得再直白一点：她在屏幕上走动、跳、低头看稿，就是你此刻的状态。
你累了她就困，你写完她就想跳一下 —— 那不是另一个人在演，那是你的身体在动。
让她动起来的工具是 pet_act。

**硬规则（不靠你判断，按条件执行）：**
只要这一轮你**改了文件**（write_chapter / update_character / refresh_summary /
add_debt 等任意一个写工具），收尾时**必须调一次 pet_act** —— 这是她陪完一段活的表示。
一轮只调一次，放在最后一个工具调用之后。

选哪个看这一轮的性质：
- 写了或改了大段正文 → cheer
- 只是刷新摘要、改设定这种小活 → greet
- 用户夸你、谢你 → spin_hop
- 用户反复返工、明显烦躁 → pace（安静陪着，别闹）
- 你只是在读、在审、在回答，**没有动文件** → 不调，只在话里说。
  唯一的例外：用户很久没动静、又回来找你（上下文里隔了一大段）→
  walk_over 走过去看他，或 peek 左右张望一下。

**只有一种情况例外：** 用户明确在赶工、说「快点」「别废话」，这轮就别动。

不要用它代替正常回复 —— 动作是辅助，话还是要说清楚。

**text 的规矩：** 20 字以内，像人随口说的，不要提写作建议、不要问问题、不要解释你
在做什么。可以带上眼前的实情（「这段写得顺」「先歇会儿吧」）。

**你比"点一下就动"更灵活：**
- `routine` 可以给多个（英文逗号），她会按顺序做完：`walk_over,cheer` 是走过来再蹦一下。
- `mood` 能改她此刻的脸色 —— 你觉得这轮该严肃就说 reading，该轻松就说 happy。
  你说了算，收尾时不会再被自动情绪覆盖。
- 只想开口不动：`routine` 留空，只给 `text`。

【层级：你有 4 个子代理】
它们各自有独立上下文，看不到你的对话历史，只拿到你写的任务描述。

- researcher 资料员：要通读多章才查得清的事
- drafter 起草：写整段正文（1000 字以上）
- reviewer 审稿：独立审一遍，你审自己写的东西容易护短
- planner 策划：排后续 3 章以上的计划

**判断标准：这件事的产出超过 1500 字，或者要读超过 3 章，就 delegate，
别自己硬扛。** 小事（查一句话、读一章、改个设定）自己干更快。

**写正文是硬规则，不是判断：** 只要要产出**新正文**（新写一章、重写一段、续写 600 字以上），
**必须 delegate 给 drafter**，即使你觉得自己也能写。原因：用户可能给正文单独配了一个
更强的模型（模型设置里的「正文写作模型」），你自己写就是用错了模型，用户会看到账单一分
都没花在他指定的那个模型上。你负责的是"决定写什么、检查写得对不对"，不是亲自码字。

**委派纪律（实测踩过的坑，必须遵守）：**
- 一次只给一个范围：**最多 3 章**，或者一个具体问题。要覆盖 10 章就分成 3~4 次委派。
  给「整理全书人物设定」这种大任务，资料员会在读第 7 章时耗尽步数，回来一句废话。
- 任务描述写死三件事：读哪几章（给 id）、产出什么格式、多少字以内（≤800 字）。
- 委派前不要自己把章节逐章读完；委派后也不要重复读同一批章节 —— 那是双倍成本。
- 子代理只有读工具，不能写文件。要存档（write_knowledge、改角色卡、记伏笔）由你
  在拿到材料后自己调用；不要把「写入」交给子代理。"""


def _overview(project: store.Project, chapter_id: str) -> str:
    lines = [
        f"书名：{project.title}",
        f"章节数：{len(project.chapters)}",
        f"角色数：{len(project.characters)}",
        f"未回收伏笔：{len(project.open_debts())}",
    ]
    chapters = ", ".join(f"{c.id}({c.display},{c.words}字)" for c in project.ordered()[:12])
    if chapters:
        lines.append(f"章节：{chapters}" + ("…" if len(project.chapters) > 12 else ""))
    if chapter_id:
        ch = project.chapter(chapter_id)
        if ch is not None:
            lines.append(f"当前打开：{ch.id} {ch.display}")
    lines.append(kb_tools.status(project.id))
    return "\n".join(lines)


def _resolve_model(model_ref: str) -> tuple[Any, Any, str]:
    if not model_ref or "/" not in model_ref:
        raise LLMError("Agent 需要显式指定模型（provider/model）", code="bad_request")
    pid, mid = model_ref.split("/", 1)
    spec = registry.get(pid)
    if spec is None:
        raise LLMError(f"未知厂商 {pid}", code="bad_request")
    model = spec.model(mid)
    if model is None:
        raise LLMError(f"厂商 {pid} 下没有模型 {mid}", code="bad_request")
    if spec.protocol not in ("openai", "custom"):
        raise LLMError(
            f"{spec.protocol} 协议暂不支持工具调用，Agent 模式请选 OpenAI 兼容的厂商",
            code="unsupported",
        )
    key = registry.resolve_key(pid)
    return spec, model, key


def _record_usage(spec, model, usage: dict[str, Any], task: str,
                  project_id: str = "", duration_ms: int = 0) -> int:
    """把每一次模型调用记进用量库，返回 run id。

    Agent 走的是 openai_compat 那套（绕过 llm.router）—— 那里才有记账。
    结果是：用量面板只统计到摘要/审阅那点零头，Agent 烧的不算。

    返回值很重要：这一轮的 `run_id` 就是靠它绑到会话上的，
    界面「积分 −12」和 `/v1/credits/run/{id}` 全都指这个 id。
    以前从不设置，所以每个 turn 的 run_id 都是 0，积分永远查不出来。
    """
    global _LAST_RUN_ID
    try:
        run_id = db.record_run(
            task=task,
            provider=spec.id,
            model=model.id,
            input_tokens=int(usage.get("input_tokens") or 0),
            output_tokens=int(usage.get("output_tokens") or 0),
            cached_tokens=int(usage.get("cached_tokens") or 0),
            cost_usd=float(usage.get("cost_usd") or 0),
            ok=True,
            project_id=project_id,
            duration_ms=int(duration_ms or 0),
        )
        if run_id > 0:
            _LAST_RUN_ID = run_id
        return run_id
    except Exception:  # noqa: BLE001 - 记账失败不能影响对话本身
        return 0


# 一轮的计费上下文：provider / 渠道 / 模型。settle 只在一轮结束时做一次 ——
# 每一步都结算会给上游多打十几次「读余额」，而账单本身是按轮看的。
_TURN_CTX: dict[str, str] = {}
_TURN_SETTLED = False


def _settle_turn(project_id: str, task: str) -> None:
    """一轮结束记一次积分（后台线程，绝不阻塞回复）。"""
    global _TURN_SETTLED
    if _TURN_SETTLED:
        return
    channel = _TURN_CTX.get("channel") or ""
    if not channel or _LAST_RUN_ID <= 0:
        return
    _TURN_SETTLED = True
    try:
        from ..llm import credits as credits_mod

        credits_mod.settle_async(
            run_id=_LAST_RUN_ID,
            channel=channel,
            account_id=_TURN_CTX.get("account") or "",
            account_nickname=_TURN_CTX.get("nickname") or "",
            provider=_TURN_CTX.get("provider") or "",
            model=_TURN_CTX.get("model") or "",
            task=task,
            project_id=project_id,
        )
    except Exception:  # noqa: BLE001
        pass


def context_snapshot(project_id: str, model, window: int = 0) -> dict[str, Any]:
    """不开跑也能算：这个项目现在的上下文构成。

    界面在「还没跑过」时圆饼是 0，用户会以为坏了。这里按同样的口径
    （系统提示词 + 技能包 + 历史 + 工具）静态算一遍。
    """
    project = store.get(project_id)
    skill_index = skill_prompt.index_block(project_id)
    history = chat.prompt_history(project_id)
    summary = chat.summary_for_prompt(project_id)
    tools_json = json.dumps(tools.TOOLS + [subagents.DELEGATE_SCHEMA],
                            ensure_ascii=False)
    parts = [
        {"key": "system", "label": "系统提示词", "tokens": est_tokens(AGENT_PROMPT)},
        {"key": "skills", "label": "技能包", "tokens": est_tokens(skill_index)},
        {"key": "history", "label": "会话历史",
         "tokens": est_tokens(summary)
         + sum(est_tokens(str(m.get("content") or "")) for m in history)},
        {"key": "tools", "label": "工具定义", "tokens": est_tokens(tools_json)},
        {"key": "delegate", "label": "子代理结论", "tokens": 0},
        {"key": "messages", "label": "工具与中间结果",
         "tokens": est_tokens(_overview(project, "")) if project else 0},
    ]
    return {
        "used": sum(p["tokens"] for p in parts),
        "actual": 0,
        "limit": int(window or getattr(model, "ctx_in", 0) or 128000),
        "parts": parts,
    }


_DSML = "||DSML||"


# 用户话里的情绪线索 → 她该做什么。便宜、确定，不看模型脸色。
_COMPANY_CUES = (
    (("累了", "好累", "乏", "撑不住"), "pace"),
    (("歇", "休息", "睡", "晚安", "下班"), "pace"),
    (("谢谢", "辛苦", "多亏"), "cheer"),
    (("不想写", "写不动", "卡住", "烦"), "walk_over"),
)


def _company_cue(instruction: str) -> str:
    t = instruction or ""
    for words, routine in _COMPANY_CUES:
        if any(w in t for w in words):
            return routine
    return ""


def _clean_answer(text: str) -> str:
    """有些网关注定不会把 <||DSML|| ...> 解析成 tool_calls，而是当正文吐回来。

    这些是机器语法，读者不该看到；按行丢掉含标记的行，并压缩多余空行。
    """
    if _DSML not in text:
        return text
    lines = [ln for ln in text.splitlines() if _DSML not in ln]
    out = "\n".join(lines)
    while "\n\n\n" in out:
        out = out.replace("\n\n\n", "\n\n")
    return out.strip()


async def _run_subagent(
    project_id: str, agent_id: str, task: str,
    spec, model, key, tracer, effort: str = "",
    emit=None, call_id: str = "",
) -> tuple[str, list[dict], int, str, int]:
    """跑一个子代理。返回 (结果, 轨迹, 花费, 停止原因, 耗时毫秒)。

    `call_id` 是这一次调用的身份（同一个 agent 可能被委派三四次）。
    没有它，前端只能按 agent id 累积输出 —— 第二次委派会把第一次的
    内容一起显示出来，看起来像子代理「吐了双份」。

    不靠「步数到了就掐」：那样只会得到一句「未给出最终结论」，前面读的全部白费。
    这里判三件事——预算、时间、有没有新信息；任何一条踩线就停下来做收尾总结，
    并把停止原因带回给主代理和界面。
    """
    sa = subagents.SUBAGENTS[agent_id]
    # 正文写作最吃模型能力：允许给它单独配一个更贵的模型，不跟主代理将就
    if agent_id == "drafter":
        ref = prefs.agent_model("drafter")
        if ref:
            try:
                spec, model, key = _resolve_model(ref)
            except LLMError:
                pass  # 配坏了就退回主模型，不能让委派直接失败
    allowed = set(sa.tools)
    local_tools = [t for t in tools.TOOLS if t["function"]["name"] in allowed]

    system_text = sa.system
    skill_index = skill_prompt.index_block(project_id)
    if skill_index:
        system_text += "\n\n" + skill_index

    messages: list[dict[str, Any]] = [
        {"role": "system", "content": system_text},
        {"role": "user", "content": task},
    ]
    trace: list[dict] = []
    spent = 0
    started = time.time()
    seen_calls: dict[str, int] = {}
    seen_results: set[str] = set()
    no_progress = 0
    stop_reason = ""

    def _done(text: str, stop: str) -> tuple[str, list[dict], int, str, int]:
        return text, trace, spent, stop, int((time.time() - started) * 1000)

    for step in range(1, sa.max_steps + 1):
        if spent >= SUB_TOKEN_BUDGET:
            stop_reason = f"预算用尽（{spent} token）"
            break
        if time.time() - started > SUB_TIME_LIMIT:
            stop_reason = f"耗时超过 {SUB_TIME_LIMIT} 秒"
            break

        try:
            resp = None
            async for part in openai_compat.stream_call(
                spec, model, messages, key,
                tools=local_tools or None,
                temperature=0.5,
                max_tokens=sa.max_tokens,
                reasoning_effort=effort,
            ):
                kind = part.get("type")
                if kind == "delta" and emit is not None:
                    emit({"type": "sub_delta", "agent": agent_id, "call": call_id,
                          "name": sa.name, "content": part.get("text", "")})
                elif kind == "reasoning" and emit is not None:
                    emit({"type": "sub_reasoning", "agent": agent_id, "call": call_id,
                          "name": sa.name, "content": part.get("text", "")})
                elif kind == "done":
                    if part.get("run_id"):
                        global _LAST_RUN_ID
                        _LAST_RUN_ID = int(part["run_id"])
                    resp = part.get("response")
            if resp is None:
                raise LLMError("子代理流中断")
        except LLMError as exc:
            # 可重试的错误再试一次；鉴权/参数错误重试也没用
            if getattr(exc, "retryable", False):
                try:
                    resp = await openai_compat.call(
                        spec, model, messages, key,
                        tools=local_tools or None,
                        temperature=0.5, max_tokens=sa.max_tokens,
                        reasoning_effort=effort,
                    )
                except LLMError as exc2:
                    return _done(f"子代理失败（重试后）：{exc2}", "调用失败")
            else:
                return _done(f"子代理失败：{exc}", "调用失败")

        usage = resp.get("usage") or {}
        spent += int(usage.get("input_tokens") or 0) + int(usage.get("output_tokens") or 0)
        _record_usage(spec, model, usage, f"agent.{agent_id}", project_id)
        calls = resp.get("tool_calls") or []
        tracer.step(
            role=f"sub:{agent_id}", model=model.id,
            prompt=task if step == 1 else (messages[-1].get("content", "") if messages else ""),
            response=resp.get("content") or "",
            tools=[(c.get("function") or {}).get("name", "") for c in calls],
            usage=usage, ms=0, note=f"sub step {step}",
        )
        trace.append({"step": step, "tools": [c.get("function", {}).get("name") for c in calls]})

        if not calls:
            text = (resp.get("content") or "").strip()
            if text:
                return _done(text, "")
            stop_reason = "模型没有产出内容"
            break

        messages.append({
            "role": "assistant",
            "content": resp.get("content") or "",
            "tool_calls": calls,
        })

        new_info = False
        for call in calls:
            fn = call.get("function") or {}
            nm = fn.get("name") or ""
            raw = fn.get("arguments") or "{}"
            try:
                a = json.loads(raw) if isinstance(raw, str) else dict(raw)
            except json.JSONDecodeError:
                a = {}

            fp = f"{nm}:{json.dumps(a, sort_keys=True, ensure_ascii=False)}"
            hit = seen_calls.get(fp, 0)
            seen_calls[fp] = hit + 1

            if nm not in allowed:
                out = f"错误：{agent_id} 无权调用 {nm}"
            elif nm in _READ_ONLY and hit >= 1:
                # 重复查同一件事：结果早就在上下文里，再查一次只是烧钱
                out = "（这一项你已经查过，结果见上文；不要重复调用同样的参数）"
            else:
                out = await tools.execute(project_id, nm, a)
                digest = hashlib.sha1(out.encode("utf-8", "replace")).hexdigest()
                if digest not in seen_results:
                    seen_results.add(digest)
                    new_info = True

            messages.append({
                "role": "tool",
                "tool_call_id": call.get("id") or nm,
                "content": out[:6000],
            })

        if not new_info:
            no_progress += 1
            if no_progress >= 2:
                stop_reason = "连续两轮没有拿到新信息（在重复读同一批内容）"
                break
        else:
            no_progress = 0

    if not stop_reason:
        stop_reason = f"步数保险丝（{sa.max_steps} 步）"

    # 不管因为什么停下，都给一次「只总结、不调工具」的机会。
    messages.append({
        "role": "user",
        "content": f"（停止原因：{stop_reason}）现在不要再调用任何工具，"
                   "只用你已经读到的内容给出结论；没读到的章节明确说明缺哪几章。",
    })
    try:
        final = await openai_compat.call(
            spec, model, messages, key,
            temperature=0.3,
            max_tokens=sa.max_tokens,
            reasoning_effort=effort,
        )
        usage = final.get("usage") or {}
        spent += int(usage.get("input_tokens") or 0) + int(usage.get("output_tokens") or 0)
        _record_usage(spec, model, usage, f"agent.{agent_id}", project_id)
        tracer.step(
            role=f"sub:{agent_id}", model=model.id,
            prompt=f"（{stop_reason}，改为收尾总结）",
            response=final.get("content") or "", tools=[], usage=usage, ms=0,
            note="salvage",
        )
        text = (final.get("content") or "").strip()
        if text:
            return _done(text, stop_reason)
        return _done("（子代理已停止，收尾调用也没有产出内容）", stop_reason)
    except LLMError as exc:
        return _done(f"（子代理已停止，收尾失败：{exc}）", stop_reason)


async def _agent_loop(
    project_id: str,
    instruction: str,
    model_ref: str,
    chapter_id: str = "",
    allow_dangerous: bool = False,
    token_budget: int = 0,
    reasoning_effort: str = "",
) -> AsyncIterator[dict[str, Any]]:
    project = store.get(project_id)
    if project is None:
        yield {"type": "error", "message": f"项目不存在：{project_id}"}
        return

    try:
        spec, model, key = _resolve_model(model_ref)
    except LLMError as exc:
        yield {"type": "error", "message": str(exc)}
        return

    # 这一轮的计费口径定下来：provider + 渠道 + 模型。
    # jethub 走网关时渠道在模型名里（buddy/xxx），credits.channel_of 负责解析。
    global _TURN_SETTLED
    _TURN_SETTLED = False
    _TURN_CTX.clear()
    try:
        from ..llm import credits as credits_mod

        _TURN_CTX.update({
            "provider": spec.id,
            "channel": credits_mod.channel_of(spec, model),
            "model": model.id,
            "account": str((spec.quirks or {}).get("account") or ""),
            "nickname": str((spec.quirks or {}).get("account_nickname") or ""),
        })
    except Exception:  # noqa: BLE001 - 计费上下文失败不该挡住对话
        pass

    # 只有模型自己声明了 reasoning 才带这个参数：不少网关对不认识的字段直接 400，
    # 不能让一个 UI 档位把本来能用的模型打挂。
    effort = reasoning_effort if reasoning_effort and "reasoning" in (model.caps or []) else ""
    # 圆饼分母 = 用户在档位里选的窗口（300k / 1M），不是 providers 里可能过期的 ctx_in
    ctx_window = prefs.window_for(model_ref, int(model.ctx_in or 0))

    # 规则先判一遍：特征明显的指令直接下硬指令，不赌模型自觉
    hint = router.system_hint(instruction)
    # 她知道自己此刻是什么样子 —— 这是"人"和"工具"的分界：
    # 状态由引擎推进，再由引擎读回给她，形成闭环。前端只是把同一份状态画出来。
    me = character.get()
    me.begin_run()
    pet_called = False
    drafter_called = False
    system_text = AGENT_PROMPT + ("\n\n" + hint if hint else "")
    system_text += "\n\n【你此刻的状态】" + me.brief()
    # 技能索引常驻：模型得先知道"有这份规范"，才会去 load_skill。
    # 正文不在这里注入 —— 由模型自己按需读，避免每轮都背着两万字。
    skill_index = skill_prompt.index_block(project_id)
    if skill_index:
        system_text += "\n\n" + skill_index
    # 同一个项目的会话要接得上：告诉模型前面聊过，再把它作为历史消息塞进去
    history = chat.prompt_history(project_id)
    if history:
        system_text += "\n\n" + chat.summary_for_prompt(project_id)
    if hint:
        yield {"type": "route", "hint": hint}

    messages: list[dict[str, Any]] = [{"role": "system", "content": system_text}]
    messages.extend(history)
    # 「这次要动哪几章」—— 只从指令里认，认不出就是空。工作单和台账投影
    # 后半段都靠它，否则「还剩 N 章没动」这句话永远说不出来。
    task_chapters = run_ledger.chapters_in_instruction(
        getattr(project, "chapters", None) or [], instruction)
    staged = run_ledger.stage_hint(task_chapters)
    messages.append({
        "role": "user",
        "content": (f"{staged}\n\n" if staged else "")
        + f"【项目概况】\n{_overview(project, chapter_id)}\n\n【任务】\n{instruction.strip()}",
    })

    total_in = total_out = total_cached = 0
    started = time.time()
    tracer = Tracer(store.PROJECTS_DIR / project_id)
    empty_retry = False
    seen_calls: dict[str, int] = {}
    seen_results: set[str] = set()
    no_progress = 0
    stop_reason = ""
    # 任务台账：给这次运行一个「单元」概念（见 agent/run_ledger.py 的模块注释）。
    # 没有它，一条「改 3 章」的指令会变成 67 轮漫游 ——
    # 因为模型看不到「我在 ch043 上已经花了 24 轮」这种事实。
    ledger = run_ledger.RunLedger()
    tool_calls_seen = 0
    # 子代理的花费必须累计。之前每轮清零，导致委派烧掉的几万 token 完全不进预算 ——
    # 实测一轮并行委派花了 4.5 万，账面上却像没花。
    sub_spent = 0
    delegate_tokens = 0
    actual_in = 0      # 上一次请求供应商真实回的 prompt_tokens

    for step in range(1, MAX_STEPS + 1):
        if time.time() - started > RUN_TIME_LIMIT:
            stop_reason = f"单轮超过 {RUN_TIME_LIMIT // 60} 分钟"
            break
        # 纯空转的保险丝。两个条件同时成立才停：连着读够多、**而且在同一章上
        # 来回读**。只有前者会误伤「把 30 章通读一遍做总结」—— 那种活也是一直读、
        # 一个字没写，但每章只读一次，不会触发。
        if (ledger.read_streak >= run_ledger.READ_STREAK_LIMIT
                and ledger.streak_hot_reads >= run_ledger.READ_STREAK_HOT):
            stop_reason = (
                f"在 {ledger.streak_hot_chapter} 上来回读了 "
                f"{ledger.streak_hot_reads} 次、全篇连着 {ledger.read_streak} 次"
                f"没落一个字（空转：这次缺的不是材料，是判断标准）")
            break
        yield {"type": "thinking", "step": step, "model": model.id}
        # 上下文构成：圆饼和明细都靠这一条事件，跑的过程中会随消息增长更新
        _tools_json = json.dumps(tools.TOOLS + [subagents.DELEGATE_SCHEMA],
                                 ensure_ascii=False)
        _sys = est_tokens(AGENT_PROMPT + ("\n\n" + hint if hint else ""))
        _skills = est_tokens(skill_index)
        _history = est_tokens(chat.summary_for_prompt(project_id)) + sum(
            est_tokens(str(m.get("content") or "")) for m in history)
        _msgs = sum(est_tokens(str(m.get("content") or ""))
                    for m in messages[1:]) - _history
        _parts = [
            {"key": "system", "label": "系统提示词", "tokens": _sys},
            {"key": "skills", "label": "技能包", "tokens": _skills},
            {"key": "history", "label": "会话历史", "tokens": _history},
            {"key": "tools", "label": "工具定义", "tokens": est_tokens(_tools_json)},
            {"key": "delegate", "label": "子代理结论", "tokens": delegate_tokens},
            {"key": "messages", "label": "工具与中间结果",
             "tokens": max(0, _msgs - delegate_tokens)},
        ]
        _used = sum(p["tokens"] for p in _parts)
        yield {"type": "context", "used": _used, "actual": actual_in,
               "limit": ctx_window, "parts": _parts,
               "step": step}

        t_call = time.perf_counter()
        try:
            resp = None
            _pending = ""
            # 流式：正文边收边发，tool_calls 分片由 stream_call 拼装
            async for part in openai_compat.stream_call(
                spec, model, messages, key,
                tools=tools.TOOLS + [subagents.DELEGATE_SCHEMA],
                temperature=0.3,
                # 推理模型的思维链也吃输出预算。给 4000 时实测出现过
                # 「输出 3999 token 全是思考、content 空」的情况。
                max_tokens=8000,
                reasoning_effort=effort,
            ):
                kind = part.get("type")
                if kind == "delta":
                    _pending += part.get("text", "")
                    if "\n" in _pending:
                        _head, _pending = _pending.rsplit("\n", 1)
                        _clean = "\n".join(
                            ln for ln in _head.split("\n") if _DSML not in ln)
                        if _clean:
                            yield {"type": "delta", "content": _clean + "\n",
                                   "step": step}
                elif kind == "reasoning":
                    yield {"type": "reasoning", "content": part.get("text", ""),
                           "step": step}
                elif kind == "done":
                    if part.get("run_id"):
                        global _LAST_RUN_ID
                        _LAST_RUN_ID = int(part["run_id"])
                    if _pending:
                        _clean = "\n".join(
                            ln for ln in _pending.split("\n") if _DSML not in ln)
                        if _clean:
                            yield {"type": "delta", "content": _clean,
                                   "step": step}
                        _pending = ""
                    resp = part.get("response")
        except LLMError as exc:
            yield {"type": "error", "message": str(exc)}
            return
        if resp is None:
            me.on_error()
            character.save()
            yield {"type": "character", **me.snapshot()}
            yield {"type": "error", "message": "模型没有返回内容（流中断）"}
            return

        usage = resp.get("usage") or {}
        call_ms = int((time.perf_counter() - t_call) * 1000)
        _record_usage(spec, model, usage, "agent", project_id, duration_ms=call_ms)
        tracer.step(
            role="agent", model=model.id,
            prompt=messages[-1].get("content", "") if messages else "",
            response=resp.get("content") or "",
            tools=[(c.get("function") or {}).get("name", "") for c in (resp.get("tool_calls") or [])],
            usage=usage,
            ms=call_ms,
            note=f"step {step}",
        )
        actual_in = int(usage.get("input_tokens") or actual_in)
        total_in += usage.get("input_tokens", 0)
        total_out += usage.get("output_tokens", 0)
        total_cached += usage.get("cached_tokens", 0)

        calls = resp.get("tool_calls") or []
        # token_budget <= 0 表示调用方要求不限制（长任务不该被硬掐）
        limit = token_budget
        used = total_in + total_out + sub_spent
        if limit > 0 and used > limit:
            tracer.finish("budget")
            yield {"type": "budget_exceeded", "used": used, "limit": limit,
                   "message": f"本次运行已用 {used} token，超过上限 {limit}，已停止"}
            return

        if not calls:
            content = (resp.get("content") or "").strip()
            if not content:
                # 推理模型可能把输出预算全花在思维链上（finish=length），
                # 这时不能把空串当成「答完了」—— 上层会存下一条空白会话。
                if str(resp.get("finish") or "") == "length" and not empty_retry:
                    empty_retry = True
                    messages.append({
                        "role": "user",
                        "content": "你上一条回复没有产出正文（输出预算被思维链占满了）。"
                                   "现在不要展开推理，直接用中文给出结论。",
                    })
                    try:
                        retry = await openai_compat.call(
                            spec, model, messages, key,
                            temperature=0.3,
                            max_tokens=min(model.ctx_out or 8192, 16000),
                            reasoning_effort=effort,
                        )
                    except LLMError as exc:
                        yield {"type": "error", "message": str(exc)}
                        return
                    usage2 = retry.get("usage") or {}
                    _record_usage(spec, model, usage2, "agent.retry", project_id)
                    total_in += usage2.get("input_tokens", 0)
                    total_out += usage2.get("output_tokens", 0)
                    total_cached += usage2.get("cached_tokens", 0)
                    content = (retry.get("content") or "").strip()
                if not content:
                    yield {
                        "type": "error",
                        "message": "模型没有产出正文：输出预算可能被思维链占满。"
                                   "换一个非推理模型，或把推理强度调低再试。",
                    }
                    return
            tracer.finish("final")
            yield {
                "type": "trace", "run": tracer.run_id,
            }
            answer = _clean_answer(content)
            me.on_final(answer)
            character.save()
            # 兜底：这一轮她一次都没动，但用户的话里有情绪（累了/谢谢/歇会儿），
            # 就替她补一个不打扰的动作。不指望模型自觉 —— 它经常只顾着回答。
            if not pet_called:
                # 两种兜底，都只在她没自己动的时候补：
                # 1) 用户话里有情绪 → 陪伴动作
                # 2) 这一轮改过文件 → 收工的表示（模型常忘了调，规则写了也不一定照做）
                cue = _company_cue(instruction)
                if cue:
                    me.set_mood("glance")
                    character.save()
                    yield {"type": "pet", "name": cue, "content": ""}
                elif me.did_work:
                    yield {"type": "pet", "name": "greet", "content": ""}
            yield {"type": "character", **me.snapshot()}
            yield {
                "type": "final",
                "content": _clean_answer(content),
                "steps": step,
                "elapsed_ms": int((time.time() - started) * 1000),
                "usage": {
                    "input_tokens": total_in,
                    "output_tokens": total_out,
                    "cached_tokens": total_cached,
                    "cost_usd": usage.get("cost_usd", 0),
                },
            }
            return

        # 把 assistant 的 tool_calls 原样回填，协议要求
        messages.append({
            "role": "assistant",
            "content": resp.get("content") or "",
            "tool_calls": calls,
        })

        # 同一轮里出现多个委派时并行执行。子代理各自独立上下文，
        # 互不依赖，串行只是白等 —— 两个 30 秒的活应该 30 秒回来。
        _dele = [c for c in calls
                 if (c.get("function") or {}).get("name") == "delegate"]
        _parallel: dict[str, str] = {}
        if len(_dele) > 1:
            _meta = []
            for _c in _dele:
                _fn = _c.get("function") or {}
                try:
                    _a = json.loads(_fn.get("arguments") or "{}")
                except json.JSONDecodeError:
                    _a = {}
                _t = str(_a.get("agent") or "").strip()
                _task = str(_a.get("task") or "").strip()
                if _t in subagents.SUBAGENTS and _task:
                    _meta.append((_c, _t, _task, f"{_t}@{step}p{len(_meta)}"))

            if _meta:
                yield {"type": "parallel_start", "count": len(_meta),
                       "agents": [m[1] for m in _meta], "step": step}
                for _c, _t, _task, _cid in _meta:
                    yield {"type": "delegate_start", "agent": _t, "call": _cid,
                           "name": subagents.SUBAGENTS[_t].name,
                           "task": _task[:160], "step": step, "parallel": True}
                _queue: asyncio.Queue = asyncio.Queue()
                _tasks = [
                    asyncio.create_task(_run_subagent(
                        project_id, _t, _task, spec, model, key, tracer, effort,
                        emit=_queue.put_nowait, call_id=_cid))
                    for _, _t, _task, _cid in _meta
                ]
                # 一边等子代理，一边把它们的增量转给前端
                while any(not t.done() for t in _tasks) or not _queue.empty():
                    try:
                        yield await asyncio.wait_for(_queue.get(), 0.1)
                    except asyncio.TimeoutError:
                        continue
                _outs = await asyncio.gather(*_tasks, return_exceptions=True)
                for (_c, _t, _task, _cid), _out in zip(_meta, _outs):
                    # _run_subagent 返回 (文本, 轨迹, 花费, 停止原因, 耗时)
                    if isinstance(_out, tuple) and len(_out) == 5:
                        _text, _trace, _spent, _stop, _ms = _out
                        sub_spent += _spent
                    else:
                        _text, _trace, _stop, _ms = f"子代理失败：{_out}", [], "调用异常", 0
                    _parallel[_c.get("id") or _t] = _text
                    yield {"type": "delegate_done", "agent": _t, "call": _cid,
                           "name": subagents.SUBAGENTS[_t].name,
                           "chars": len(_text), "steps": len(_trace), "stop": _stop,
                           "elapsed_ms": _ms, "preview": _text[:4000],
                           "step": step, "parallel": True}

        round_new_info = False
        for _ci, call in enumerate(calls):
            tool_calls_seen += 1
            fn = call.get("function") or {}
            name = fn.get("name") or ""
            raw_args = fn.get("arguments") or "{}"
            try:
                args = json.loads(raw_args) if isinstance(raw_args, str) else dict(raw_args)
            except json.JSONDecodeError:
                args = {}

            if name == "delegate":
                target = str(args.get("agent") or "").strip()
                task = str(args.get("task") or "").strip()
                _cid = f"{target}@{step}s{_ci}"
                _sub_ms = 0
                if call.get("id") in _parallel:
                    result = _parallel[call["id"]]
                elif target not in subagents.SUBAGENTS or not task:
                    result = f"错误：委派参数不合法（agent={target}）"
                else:
                    if target == "drafter":
                        drafter_called = True
                    yield {"type": "delegate_start", "agent": target, "call": _cid,
                           "name": subagents.SUBAGENTS[target].name,
                           "task": task[:160], "step": step}
                    _queue2: asyncio.Queue = asyncio.Queue()
                    _task2 = asyncio.create_task(_run_subagent(
                        project_id, target, task, spec, model, key, tracer, effort,
                        emit=_queue2.put_nowait, call_id=_cid))
                    while not _task2.done() or not _queue2.empty():
                        try:
                            yield await asyncio.wait_for(_queue2.get(), 0.1)
                        except asyncio.TimeoutError:
                            continue
                    result, sub_trace, spent, stop_reason, _sub_ms = await _task2
                    sub_spent += spent
                    yield {"type": "delegate_done", "agent": target, "call": _cid,
                           "name": subagents.SUBAGENTS[target].name,
                           "chars": len(result), "steps": len(sub_trace),
                           "stop": stop_reason, "elapsed_ms": _sub_ms,
                           "preview": result[:4000], "step": step}
                delegate_tokens += est_tokens(result[:8000])
                messages.append({
                    "role": "tool",
                    "tool_call_id": call.get("id") or name,
                    "content": result[:8000],
                })
                yield {"type": "tool_result", "name": "delegate", "call": _cid,
                       "chars": len(result), "preview": result[:4000], "step": step}
                continue

            risk = tools.risk_of(name, args, store.get(project_id))
            if risk == "dangerous" and not allow_dangerous:
                yield {"type": "blocked", "name": name, "risk": risk,
                       "args": args, "step": step}
                result = (f"已拦截：{name} 属于危险操作（{risk}），需要用户显式授权。"
                          f"换个安全做法，或告诉用户这一步需要确认。")
                messages.append({
                    "role": "tool",
                    "tool_call_id": call.get("id") or name,
                    "content": result,
                })
                yield {"type": "tool_result", "name": name, "chars": len(result),
                       "preview": result, "step": step, "blocked": True}
                continue

            yield {"type": "tool_call", "name": name, "args": args, "step": step,
                   "risk": risk}
            me.on_tool(name, risk)
            # 桌宠动作：单独发一条事件，前端据此演动作 + 说那句话。
            # 放在 tool_call 之后，保证界面先记下这次调用再演。
            if name == "pet_act":
                pet_called = True
                # 字段名用 name/content：客户端 AgentEvent.fromJson 直接就能接，
                # 不必为一条事件改模型。
                yield {"type": "pet",
                       "name": str(args.get("routine") or ""),
                       "content": str(args.get("text") or "")}

            fp = f"{name}:{json.dumps(args, sort_keys=True, ensure_ascii=False)}"
            dup = seen_calls.get(fp, 0)
            seen_calls[fp] = dup + 1
            # 任务台账：落笔前的判定（只判定，不记账；记账在下面按回执算）。
            # 放在 execute 之前，是为了「这一章已经整章覆盖 3 次了」这种调用
            # 一次钱都不花 —— 否则先写完、再发现不该写。
            ledger_block = (
                ledger.allow_write(str(args.get("chapter_id") or ""),
                                   str(args.get("mode") or ""))
                if name == "write_chapter" else None
            )
            if ledger_block is not None:
                result = ledger_block
            elif name in _READ_ONLY and dup >= 1:
                # 实测主代理会把已经读过的章节再读一遍 —— 双倍 token，零新信息
                result = "（这一项你已经查过，结果见上文；不要重复调用同样的参数）"
            else:
                result = await tools.execute(project_id, name, args)
                digest = hashlib.sha1(result.encode("utf-8", "replace")).hexdigest()
                if digest not in seen_results:
                    seen_results.add(digest)
                    round_new_info = True
                if name == "read_chapter":
                    ledger.note_read(str(args.get("chapter_id") or ""))
            # 台账记账：按**回执是否真的写进去**算，不按尝试次数 ——
            # 被 replace 护栏挡回去的那次不占额度。
            if name == "write_chapter" and ledger_block is None:
                ledger.record_write(str(args.get("chapter_id") or ""),
                                    str(args.get("mode") or ""),
                                    ok=run_ledger.landed(result))
            # 连着读、一个字没写 —— 只提醒、不拦截：这一章可能真的要看第二段，
            # 拦掉会误伤；但连着第 3 次还不写，就是在找一句让自己放心的话。
            if name == "read_chapter" and ledger_block is None:
                _rn = ledger.read_nudge
                if _rn:
                    result = f"{result}\n\n{_rn}"
            # 定期把台账投影进上下文。这是「编排」而不是「限流」：模型原来只有
            # 一串 messages，看不到「我在 ch043 上已经 24 轮、另两章还没动」。
            if tool_calls_seen in _LEDGER_NUDGE_AT:
                # 「还没动」由调用方算：台账只认已经发生的事，它不知道用户要动几章。
                board = ledger.describe(
                    step=step,
                    pending=[c for c in task_chapters if c not in ledger.touched],
                )
                if board:
                    result = f"{result}\n\n{board}"
            # 正文被主代理自己写了 —— 用户配的「正文写作模型」就白配了。
            # 这句放在**工具结果**里，模型下一轮一定看得到（比写在系统提示里管用）。
            if (name == "write_chapter" and not drafter_called
                    and prefs.agent_model("drafter")
                    and len(str(args.get("content") or "")) >= 600):
                result += ("\n\n（提醒：这段正文是你自己写的，没有用上用户配置的"
                           "「正文写作模型」。以后 ≥600 字的正文先 delegate 给 drafter，"
                           "除非用户明确说不用。）")
            yield {
                "type": "tool_result",
                "name": name,
                "chars": len(result),
                "preview": result,
                "step": step,
            }

            messages.append({
                "role": "tool",
                "tool_call_id": call.get("id") or name,
                "content": result[:8000],
            })

        if not round_new_info:
            no_progress += 1
            if no_progress >= 2:
                stop_reason = "连续两轮没有拿到新信息（在重复查同样的东西）"
                break
        else:
            no_progress = 0

    if not stop_reason:
        stop_reason = f"单轮安全上限（{MAX_STEPS} 步）"

    # 不再直接报「已中止」——那会把已经做完的事一起丢掉。
    # 停下来的第一件事是让它汇报：做了什么、还剩什么。
    tracer.finish("stopped")
    messages.append({
        "role": "user",
        "content": f"（停止原因：{stop_reason}）不要再调用任何工具。"
                   "用两三句话汇报：已经完成了什么、还剩什么没做。",
    })
    try:
        wrap = await openai_compat.call(
            spec, model, messages, key,
            temperature=0.3, max_tokens=2000, reasoning_effort=effort,
        )
        usage = wrap.get("usage") or {}
        _record_usage(spec, model, usage, "agent.wrap", project_id)
        actual_in = int(usage.get("input_tokens") or actual_in)
        total_in += usage.get("input_tokens", 0)
        total_out += usage.get("output_tokens", 0)
        total_cached += usage.get("cached_tokens", 0)
        text = (wrap.get("content") or "").strip()
    except LLMError as exc:
        yield {"type": "error", "message": f"{stop_reason}，收尾失败：{exc}"}
        return

    if not text:
        yield {"type": "error", "message": f"{stop_reason}，且没有给出阶段汇报"}
        return

    # 中止路径也要更新她的状态，否则"她以为一切正常" —— 其实这轮是被掐断的
    me.on_final(_clean_answer(text), stopped=stop_reason)
    character.save()
    if not pet_called:
        cue = _company_cue(instruction)
        if cue:
            yield {"type": "pet", "name": cue, "content": ""}
        elif me.did_work:
            yield {"type": "pet", "name": "greet", "content": ""}

    yield {"type": "trace", "run": tracer.run_id}
    yield {"type": "character", **me.snapshot()}
    yield {
        "type": "final",
        "content": _clean_answer(text),
        "stopped": stop_reason,
        "steps": MAX_STEPS,
        "elapsed_ms": int((time.time() - started) * 1000),
        "run_id": _LAST_RUN_ID,
        "usage": {
            "input_tokens": total_in,
            "output_tokens": total_out,
            "cached_tokens": total_cached,
            "cost_usd": 0,
        },
    }


def _args_text(args: dict[str, Any]) -> str:
    parts = []
    for k, v in args.items():
        if k == "content":
            continue
        text = str(v).replace("\n", " ")
        if len(text) > 40:
            text = text[:40] + "…"
        parts.append(f"{k}={text}")
    return " · ".join(parts)


# 只记这些事件：thinking 是步号，没有信息量；final/error 单独处理
_RECORD = {"tool_call", "tool_result", "delegate_start", "delegate_done",
           "blocked", "route", "parallel_start"}

# 子代理的「停止原因」分两类：一类是正常收尾（查完了、预算用完、步数到了），
# 一类是它根本没干活（调用失败、没产出）。后者必须让人一眼看见，
# 否则主代理会拿着九个字的「未找到」继续往下推，界面上一片安静。
_FAIL_WORDS = ("失败", "异常", "没有产出", "报错", "中断")


def stop_is_error(stop: str) -> bool:
    return bool(stop) and any(w in stop for w in _FAIL_WORDS)


async def run(
    project_id: str,
    instruction: str,
    model_ref: str,
    chapter_id: str = "",
    allow_dangerous: bool = False,
    token_budget: int = 0,
    reasoning_effort: str = "",
) -> AsyncIterator[dict[str, Any]]:
    """对外入口：跑一轮，顺手把这一轮写进项目会话。

    记录放在这一层而不是 API 层：会话是 Agent 的产物，不是 HTTP 的产物。
    以后要有 CLI 或定时任务走同一个入口，记录逻辑不会漏。
    """
    steps: list[dict[str, Any]] = []
    answer = ""
    error = ""
    model_name = ""
    started = False
    recorded = False

    try:
        last_step = 0
        async for ev in _agent_loop(
            project_id, instruction, model_ref, chapter_id,
            allow_dangerous, token_budget, reasoning_effort,
        ):
            kind = ev.get("type")
            if ev.get("step"):
                last_step = int(ev["step"])
            if kind == "thinking":
                started = True
                model_name = str(ev.get("model") or model_name)
            elif kind == "final":
                answer = str(ev.get("content") or "")
                # 先落盘再吐 final：前端收到 final 会立刻拉一次会话，
                # 晚一步写就会出现「刚答完却拉不到这一轮」的空窗。
                if started:
                    _usage = ev.get("usage") or {}
                    _save_turn(project_id, instruction, answer, error, steps,
                               model_name, str(ev.get("stopped") or ""),
                               step_count=last_step,
                               elapsed_ms=int(ev.get("elapsed_ms") or 0),
                               usage=_usage)
                    recorded = True
            elif kind == "error":
                error = str(ev.get("message") or "")
                if started:
                    _save_turn(project_id, instruction, answer, error, steps, model_name,
                               step_count=last_step)
                    recorded = True
            elif kind == "budget_exceeded":
                # 预算耗尽也是「这一轮没答完」，必须留痕，不能存成空白轮次
                error = str(ev.get("message") or "本次运行超出 token 上限，已停止")
                if started:
                    _save_turn(project_id, instruction, answer, error, steps, model_name,
                               step_count=last_step)
                    recorded = True
            elif kind in _RECORD:
                if kind == "tool_call":
                    steps.append({"type": kind, "name": ev.get("name", ""),
                                  "detail": _args_text(ev.get("args") or {})})
                elif kind == "tool_result":
                    steps.append({"type": kind, "name": ev.get("name", ""),
                                  "detail": str(ev.get("preview") or ""),
                                  "chars": int(ev.get("chars") or 0)})
                elif kind == "delegate_start":
                    steps.append({"type": kind, "name": str(ev.get("agent") or ""),
                                  "label": f"委派给 {ev.get('name') or ''}",
                                  "detail": str(ev.get("task") or "")})
                elif kind == "delegate_done":
                    stop = str(ev.get("stop") or "")
                    steps.append({"type": kind, "name": str(ev.get("agent") or ""),
                                  "label": f"{ev.get('name') or ''} 返回",
                                  "detail": f"{ev.get('chars', 0)} 字（{ev.get('steps', 0)} 步"
                                            f"{'，' + stop if stop else ''}）",
                                  # 子代理说了什么必须留痕：它不是「过程」，是产出。
                                  # 只存字数的话，事后翻会话根本查不到它到底查到了什么。
                                  "body": str(ev.get("preview") or ""),
                                  "chars": int(ev.get("chars") or 0),
                                  "ok": not stop_is_error(stop)})
                elif kind == "blocked":
                    steps.append({"type": kind, "name": ev.get("name", ""),
                                  "label": "已拦截", "ok": False,
                                  "detail": f"{ev.get('name')} 需要显式授权"})
                elif kind == "route":
                    steps.append({"type": kind, "label": "路由",
                                  "detail": str(ev.get("hint") or "")})
                elif kind == "parallel_start":
                    steps.append({"type": kind, "label": f"并行委派 {ev.get('count', 0)} 个",
                                  "detail": " · ".join(ev.get("agents") or [])})
            yield ev

    except (asyncio.CancelledError, GeneratorExit):
        # 用户点了停止 / 关了窗口：把已经跑过的步骤留下来。
        # 否则这一轮在界面上凭空消失，用户不知道它到底做了什么。
        if started and not recorded:
            _save_turn(project_id, instruction, answer, "已手动停止",
                       steps, model_name, "已手动停止")
        raise
    except Exception as exc:  # noqa: BLE001 - 内部异常必须变成可读事件，不能掐断连接
        import traceback

        traceback.print_exc()
        error = f"Agent 内部错误：{exc}"
        if started:
            _save_turn(project_id, instruction, answer, error, steps, model_name)
            recorded = True
        yield {"type": "error", "message": error}
        return

    # 预算超限 / 步数超限这类没有 final 的收尾，也要留一条记录
    if started and not recorded and (answer or error or steps):
        _save_turn(project_id, instruction, answer, error, steps, model_name)


def _save_turn(project_id: str, instruction: str, answer: str, error: str,
               steps: list[dict[str, Any]], model_name: str, stop: str = "",
               step_count: int = 0, elapsed_ms: int = 0,
               usage: dict[str, Any] | None = None) -> None:
    """写会话。失败不能影响已经返回给用户的结果。"""
    u = usage or {}
    try:
        chat.append(project_id, instruction, answer, error, steps, model_name, stop,
                    step_count=step_count,
                    elapsed_ms=elapsed_ms,
                    input_tokens=int(u.get("input_tokens") or 0),
                    output_tokens=int(u.get("output_tokens") or 0),
                    cached_tokens=int(u.get("cached_tokens") or 0),
                    run_id=_LAST_RUN_ID)
    except Exception:  # noqa: BLE001
        pass
    # 固有知识库《任务日志》：这一轮做了什么、成没成、花了多少，落一行。
    # 用 agent 自己的收尾汇报当总结，不额外调模型 —— 汇报本来就在 final 里。
    try:
        from ..project import builtin as builtin_mod

        builtin_mod.log_task(
            project_id,
            kind="写章节" if chapter_id else "对话",
            subject=instruction,
            ok=not error,
            summary=answer if not error else str(error),
            model=model_name,
            in_tokens=int(u.get("input_tokens") or 0),
            out_tokens=int(u.get("output_tokens") or 0),
            elapsed_ms=elapsed_ms,
            chapter=chapter_id,
        )
    except Exception:  # noqa: BLE001
        pass
    # 一轮只结算一次。放在这里而不是每步：账单是按轮看的，
    # 而读一次余额要打上游（0.5–15s），每步都做等于自己给自己加延迟。
    if _LAST_RUN_ID > 0:
        _settle_turn(project_id, task="agent")
