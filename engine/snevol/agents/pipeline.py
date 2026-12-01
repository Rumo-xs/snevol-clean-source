"""多 Agent 编排：总策划 → 构思 → 写作 ⇄ 审阅，卡住时叫灵感。

产物契约固定：
    Director  → {"thread", "chapters":[{title,goal,beats,turns}]}
    Architect → {"pov","scenes","debts","hooks"}
    Writer    → 正文
    Critic    → {"verdict","issues"}

审阅判 revise 就把 hard 意见回喂写作重写，最多两轮。
"""

from __future__ import annotations

import json
import re
import time
from collections.abc import AsyncIterator
from typing import Any

from ..llm import router as llm_router
from ..llm.types import CompletionRequest, Message
from ..observability.trace import Tracer
from ..project import absorb as absorb_mod
from ..project import context as ctx_mod
from ..project import facts as facts_mod
from ..project import review as review_mod
from ..project import state as state_mod
from ..project import style as style_mod
from ..project import store
from ..skills import prompt as skill_prompt
from .roles import ARCHITECT, CRITIC, DIRECTOR, MUSE, WRITER, Role

MAX_REVISE_ROUNDS = 2


def _json_of(text: str) -> dict[str, Any]:
    raw = text.strip()
    if raw.startswith("```"):
        raw = re.sub(r"^```[a-zA-Z]*\n?", "", raw)
        raw = re.sub(r"\n?```$", "", raw)
    start, end = raw.find("{"), raw.rfind("}")
    if start < 0 or end < 0:
        return {}
    try:
        data = json.loads(raw[start:end + 1])
        return data if isinstance(data, dict) else {}
    except json.JSONDecodeError:
        return {}


def _settings(project: store.Project) -> str:
    parts = [f"书名：{project.title}", f"前提：{project.premise or '（未填）'}"]
    if project.logline:
        parts.append(f"全书进展：{project.logline}")
    if project.characters:
        parts.append("角色：")
        for c in project.characters:
            parts.append(f"- {c.name}（{c.role}）：{c.desc}")
    return "\n".join(parts)


def _index(project: store.Project, limit: int = 8) -> str:
    seq = project.ordered()[-limit:]
    if not seq:
        return "（还没有章节）"
    return "\n".join(f"{c.display}：{c.summary or '（无摘要）'}" for c in seq)


def _debts(project: store.Project) -> str:
    open_debts = project.open_debts()
    if not open_debts:
        return ""
    return "\n".join(
        f"[{d.id}] {d.name}（埋于 {d.planted or '?'}，计划 {d.due or '未定'}）"
        for d in open_debts
    )


def _build(project: store.Project, role: Role, chapter_id: str, extra: dict[str, str]) -> str:
    parts: list[str] = []
    for key in role.context:
        if key in extra and extra[key]:
            parts.append(f"【{extra[key][0]}】\n{extra[key][1]}")
            continue
        if key == "settings":
            parts.append(f"【全书设定】\n{_settings(project)}")
        elif key == "index":
            parts.append(f"【已写章节】\n{_index(project)}")
        elif key == "debts":
            d = _debts(project)
            if d:
                parts.append(f"【未回收伏笔】\n{d}")
        elif key == "states":
            s = state_mod.inject_block(project, chapter_id, 600)
            if s:
                parts.append(f"【角色当前状态】\n{s}")
        elif key == "facts":
            f = facts_mod.inject_block(project, [], 700)
            if f:
                parts.append(f"【已确立事实】\n{f}")
    return "\n\n".join(parts)


async def _call(role: Role, user: str, model: str, max_tokens: int | None = None,
                project_id: str = "") -> str:
    system = role.digest()
    # 写作角色加载技能正文（怎么写），其余角色只给索引（知道有这份规范即可）。
    # 流水线一次能跑十几章，每次都把两万字规范塞进 system 会显著抬成本。
    if project_id:
        addon = skill_prompt.system_addon(
            project_id,
            instruction=user[-600:],
            task="write" if role.id == WRITER.id else "auto",
            with_body=role.id == WRITER.id,
        )
        if addon:
            system = system + "\n\n" + addon
    out, _u, _p, _m = await llm_router.complete(
        CompletionRequest(
            messages=[Message.user(user)],
            system=system,
            task=f"agent.{role.id}",
            model=model,
            max_tokens=max_tokens or role.max_tokens,
            temperature=role.temperature,
            caps=[],
        )
    )
    return out


async def plan_volume(
    project_id: str, count: int, model: str, hint: str = ""
) -> AsyncIterator[dict[str, Any]]:
    """总策划出卷纲。单独暴露出来，方便先看计划再决定写不写。"""
    project = store.get(project_id)
    if project is None:
        yield {"type": "error", "message": "项目不存在"}
        return

    user = _build(project, DIRECTOR, "", {}) + f"\n\n【任务】\n规划接下来 {count} 章。"
    if hint:
        user += f"\n方向：{hint}"

    yield {"type": "role_start", "role": DIRECTOR.id, "name": DIRECTOR.name}
    try:
        raw = await _call(DIRECTOR, user, model, project_id=project.id)
    except Exception as exc:  # noqa: BLE001
        yield {"type": "error", "message": f"{DIRECTOR.name}失败：{exc}"}
        return

    data = _json_of(raw)
    chapters = data.get("chapters") or []
    if not chapters:
        yield {"type": "error", "message": f"{DIRECTOR.name}没有产出可解析的卷纲：{raw[:200]}"}
        return

    yield {
        "type": "role_done",
        "role": DIRECTOR.id,
        "name": DIRECTOR.name,
        "thread": data.get("thread", ""),
        "chapters": chapters,
    }


async def write_volume(
    project_id: str, count: int, model: str, hint: str = ""
) -> AsyncIterator[dict[str, Any]]:
    """完整流水线：策划 → 构思 → 写作 ⇄ 审阅 → 落盘。"""
    project = store.get(project_id)
    if project is None:
        yield {"type": "error", "message": "项目不存在"}
        return

    tracer = Tracer(store.PROJECTS_DIR / project_id)
    yield {"type": "trace", "run": tracer.run_id}

    # ---- 1. 总策划 ----
    user = _build(project, DIRECTOR, "", {}) + f"\n\n【任务】\n规划接下来 {count} 章。"
    if hint:
        user += f"\n方向：{hint}"

    yield {"type": "role_start", "role": DIRECTOR.id, "name": DIRECTOR.name}
    try:
        raw = await _call(DIRECTOR, user, model, project_id=project.id)
    except Exception as exc:  # noqa: BLE001
        yield {"type": "error", "message": f"{DIRECTOR.name}失败：{exc}"}
        return
    outline = _json_of(raw)
    chapters = outline.get("chapters") or []
    tracer.step(role="director", model=model, prompt=user, response=raw,
                ms=0, note="卷纲")
    if not chapters:
        yield {"type": "error", "message": f"{DIRECTOR.name}没给出可解析的卷纲：{raw[:200]}"}
        return
    yield {
        "type": "role_done",
        "role": DIRECTOR.id,
        "name": DIRECTOR.name,
        "thread": outline.get("thread", ""),
        "chapters": chapters,
    }

    for idx, spec in enumerate(chapters[:count], 1):
        title = str(spec.get("title") or f"第{idx}章").strip()
        goal = str(spec.get("goal") or "").strip()
        beats = spec.get("beats") or []
        turns = str(spec.get("turns") or "").strip()

        # ---- 2. 构思：展开章节计划 ----
        # 续跑检测：同名章节已经有实质内容就跳过，不能重复建
        existing = next((c for c in project.chapters if c.title == title), None)
        if existing is not None and existing.words >= 500:
            yield {"type": "chapter_skipped", "chapter": existing.id,
                   "title": title, "reason": f"已有 {existing.words} 字"}
            continue
        if existing is not None:
            ch = existing          # 复用上次中断留下的空章
        else:
            try:
                ch = store.add_chapter(project_id, title)
            except ValueError:
                # 总策划偶尔会给重复标题，加序号而不是直接失败
                ch = store.add_chapter(project_id, f"{title}（{idx}）", allow_duplicate=True)
        project = store.get(project_id)
        if project is None:
            yield {"type": "error", "message": "项目读取失败"}
            return

        outline_text = (
            f"主线：{outline.get('thread', '')}\n"
            f"本章目标：{goal}\n节拍：" + "；".join(str(b) for b in beats) +
            (f"\n结尾局面：{turns}" if turns else "")
        )
        yield {"type": "role_start", "role": ARCHITECT.id, "name": ARCHITECT.name,
               "chapter": ch.id, "title": title}
        try:
            raw_plan = await _call(
                ARCHITECT,
                _build(project, ARCHITECT, ch.id, {"outline": ("本章大纲", outline_text)})
                + f"\n\n【任务】\n为《{title}》出章节计划。",
                model,
                project_id=project.id,
            )
        except Exception as exc:  # noqa: BLE001
            yield {"type": "error", "message": f"{ARCHITECT.name}失败：{exc}"}
            continue

        plan = _json_of(raw_plan)
        if plan:
            pov_name = str(plan.get("pov") or "").strip()
            if pov_name:
                c = next((x for x in project.characters if x.name == pov_name), None)
                if c:
                    ch.pov = c.id
            scenes = []
            for i, sc in enumerate(plan.get("scenes") or []):
                if not isinstance(sc, dict):
                    continue
                present_ids = []
                for nm in sc.get("present") or []:
                    cc = next((x for x in project.characters if x.name == str(nm)), None)
                    if cc:
                        present_ids.append(cc.id)
                scenes.append(store.Scene(
                    id=f"s{i+1}",
                    location=str(sc.get("location") or "")[:40],
                    intent=str(sc.get("intent") or "")[:120],
                    present=present_ids,
                ))
            if scenes:
                ch.scenes = scenes
            if plan.get("debts"):
                ch.debts = [str(x) for x in plan["debts"]][:4]
            if plan.get("hooks"):
                ch.hooks = [str(x) for x in plan["hooks"]][:4]
            store.save(project)
        yield {"type": "role_done", "role": ARCHITECT.id, "name": ARCHITECT.name,
               "chapter": ch.id, "plan": plan}

        # ---- 3. 写作 ⇄ 审阅 ----
        plan_text = json.dumps(plan, ensure_ascii=False) if plan else outline_text
        pack = ctx_mod.assemble(project, task="write", instruction="", chapter_id=ch.id)
        base_user = pack.user + f"\n\n【章节计划】\n{plan_text}"

        draft = ""
        review: dict[str, Any] = {}
        prev_hard: int | None = None
        stop_reason = ""
        for round_no in range(1, MAX_REVISE_ROUNDS + 1):
            yield {"type": "role_start", "role": WRITER.id, "name": WRITER.name,
                   "chapter": ch.id, "round": round_no}
            user_w = _build(project, WRITER, ch.id, {
                "outline": ("本章大纲", outline_text),
                "plan": ("章节计划", plan_text),
                "draft": ("本章已有正文", draft[-3000:] if draft else ""),
            })
            user_w += "\n\n" + (pack.user if not draft else "")
            if hint:
                user_w += f"\n\n【本章要求】\n{hint}"

            # 文风锚点：用数字说"这本书长什么样"，比"文笔细腻"有用
            prof = style_mod.resolve(project)
            if prof is not None:
                anchor = prof.prompt_block()
                if anchor:
                    user_w += "\n\n" + anchor
            if draft and review.get("issues"):
                user_w += "\n\n" + review_mod.as_rewrite_hint(review)
                user_w += "\n\n按上面的问题重写整章，不要只改几句。"

            try:
                draft = await _call(WRITER, user_w, model, max_tokens=WRITER.max_tokens,
                                   project_id=project.id)
            except Exception as exc:  # noqa: BLE001
                yield {"type": "error", "message": f"{WRITER.name}失败：{exc}"}
                break
            if len(draft.strip()) < 300:
                yield {"type": "error",
                       "message": f"{WRITER.name}只写了 {len(draft)} 字，停止这一章"}
                draft = ""
                break
            yield {"type": "role_done", "role": WRITER.id, "name": WRITER.name,
                   "chapter": ch.id, "chars": len(draft), "round": round_no}

            # 先落盘，审阅才有正文可读
            store.write_chapter(project_id, ch.id, draft)
            project = store.get(project_id)
            if project is None:
                break

            yield {"type": "role_start", "role": CRITIC.id, "name": CRITIC.name,
                   "chapter": ch.id, "round": round_no}
            try:
                review = await review_mod.review(project, ch.id, draft)
            except Exception as exc:  # noqa: BLE001
                review = {"verdict": "pass", "issues": [], "hard": 0, "soft": 0,
                          "note": str(exc)}
            yield {"type": "role_done", "role": CRITIC.id, "name": CRITIC.name,
                   "chapter": ch.id, "verdict": review.get("verdict"),
                   "issues": review.get("issues", [])}

            hard_now = int(review.get("hard") or 0)
            if review.get("verdict") == "pass":
                stop_reason = "审阅通过"
                break
            # 收敛判断：改了一轮但硬伤没减少，说明再改也是空转，
            # 与其硬撑第三轮把稿子改坏，不如停下来交给人。
            if prev_hard is not None and hard_now >= prev_hard:
                stop_reason = f"硬伤未减少（{prev_hard} → {hard_now}），停止重写"
                yield {"type": "converged", "chapter": ch.id,
                       "reason": stop_reason, "hard": hard_now}
                break
            prev_hard = hard_now

        if not draft:
            continue

        # ---- 4. 收尾：抽事实与状态 ----
        yield {"type": "chapter_done", "chapter": ch.id, "title": title,
               "chars": len(draft),
               "verdict": review.get("verdict", "unknown"),
               "stop_reason": stop_reason}
        # 回落失败必须说出来。之前是 except: pass，结果 ch004-006 的事实
        # 全是空的，写后面几章时"已确立事实"注入的就是空块，没人察觉。
        try:
            result = await absorb_mod.absorb(project_id, ch.id)
            if isinstance(result, dict) and result.get("ok") is False:
                yield {"type": "absorb_failed", "chapter": ch.id,
                       "reason": result.get("reason", "未知")}
            elif isinstance(result, dict):
                yield {"type": "absorb_done", "chapter": ch.id,
                       "facts": result.get("facts", 0),
                       "states": result.get("states", 0),
                       "registered": result.get("registered", 0)}
        except Exception as exc:  # noqa: BLE001
            yield {"type": "absorb_failed", "chapter": ch.id,
                   "reason": f"{type(exc).__name__}: {exc}"}

    tracer.finish("done")
    # 固有知识库《任务日志》：整卷写作是一个几小时的任务，不能只活在内存里。
    try:
        from ..project import builtin as builtin_mod

        builtin_mod.log_task(
            project_id,
            kind="整卷写作",
            subject=hint or f"{count} 章",
            ok=True,
            summary=f"写出 {len(chapters[:count])} 章，吸收完成",
            model=model,
        )
    except Exception:  # noqa: BLE001
        pass
    yield {"type": "final", "chapters": len(chapters[:count]), "run": tracer.run_id}


async def _absorb(project_id: str, chapter_id: str) -> None:
    """落盘后吸收：抽事实、抽状态，供后续章节使用。"""
    project = store.get(project_id)
    if project is None:
        return
    text = store.read_chapter(project_id, chapter_id)
    if len(text) < 200:
        return
    facts = await facts_mod.extract(project, chapter_id, text)
    if facts:
        project.facts = [f for f in project.facts if f.chapter != chapter_id]
        facts_mod.merge(project, facts)
        store.save(project)
    states = await state_mod.extract(project, chapter_id, text)
    if states:
        state_mod.merge(project, chapter_id, states)
        store.save(project)


async def inspire(project_id: str, problem: str, model: str) -> AsyncIterator[dict[str, Any]]:
    """卡住的时候叫灵感。"""
    project = store.get(project_id)
    if project is None:
        yield {"type": "error", "message": "项目不存在"}
        return
    user = _build(project, MUSE, "", {}) + f"\n\n【卡点】\n{problem}"
    yield {"type": "role_start", "role": MUSE.id, "name": MUSE.name}
    try:
        raw = await _call(MUSE, user, model, project_id=project.id)
    except Exception as exc:  # noqa: BLE001
        yield {"type": "error", "message": f"{MUSE.name}失败：{exc}"}
        return
    yield {"type": "role_done", "role": MUSE.id, "name": MUSE.name,
           "options": _json_of(raw).get("options", [])}
