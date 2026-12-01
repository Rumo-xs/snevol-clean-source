"""固有知识库：每本书从出生就带着的那一组东西。

三件事，一个入口：
1. **保留分组**「固有知识库」——建项目时先建它，于是它永远排在分组列表第一位，
   用户建的其他组一律排在它后面。空组也要落盘（分组名单只存在 index.json 里）。
2. **两篇常驻文档**：
   - `必须记忆`（always=true）：每章写作都进上下文。只有 250 字左右 ——
     超了会被 knowledge.inject 的 ALWAYS_SHARE 预算切掉，写长了等于没写。
   - `任务日志`（always=false）：每次任务结束**自动追加一行**，不检索、不注入，
     只在用户翻知识库和 agent 主动读时出现。
3. **十套题材规范预装**：从仓库 `mods/` 装进项目 `skills/`，全部 `enabled=False`。
   为什么不默认启用：每套正文 5.5k-8.6k 字，两套同时自动加载就吃满 15000 字预算，
   模型会读到一半规范就开始写。只在明确题材时开一套。

幂等：重复调用只补缺失的部分，不覆盖用户改过的记忆、不改已有技能的开关。
"""

from __future__ import annotations

import os
import time
from datetime import datetime
from pathlib import Path
from typing import Any

from .. import textio
from ..knowledge import store as kb_store
from ..paths import PKG_DIR, PROMPTS_DIR, REPO_ROOT
from ..skills import store as sk_store

#: 保留分组名。界面按第一个分组渲染，故建项目时先建它。
BUILTIN_GROUP = "固有知识库"
MEMORY_TITLE = "必须记忆"
LOG_TITLE = "任务日志"

#: 任务日志最多留多少行 / 多少字。超出后从头删最旧的条目。
LOG_MAX_ROWS = 400
LOG_MAX_CHARS = 40000

#: 常驻记忆的字数上限提醒。真实上限由 inject.ALWAYS_SHARE 决定（约 380 字）。
MEMORY_SOFT_MAX = 400

MEMORY_TEXT = """# 必须记忆

## 本书铁律（改这里，别改引擎）

- 主角底线：
- 全书不许出现：
- 称呼与视角：
- 时间线基准：

## 写法纪律

1. 写正文前先判题材，只在「固有知识库」里挑 **一套** 题材规范，用 load_skill 读它的
   「四、结构节奏」与「三、开局工程」；同时开两套等于没有规范。
2. 排剧情 / 写大纲时用规范里的 `assets/卷纲模板.md` 与 `references/02_结构节奏.md`，
   不要凭印象排章节。
3. 每章必须有一次**可数的**兑付（名次、位分、资源、关系状态、真相条数）——
   说不出来这一章兑付了什么，就是没兑付。
4. 任务结束后在「任务日志」补一句自己的判断（引擎已自动记一行事实）。

## 预算说明

本文件超过 400 字后，超出的部分不会进上下文；长设定请另建资料，别往这里堆。
"""

def _seed(name: str, fallback: str) -> str:
    """两套引擎共用 engine/prompts/builtin/ 下的文本，避免各写一份慢慢走样。"""
    try:
        return textio.read_text(PROMPTS_DIR / "builtin" / name)
    except Exception:  # noqa: BLE001
        return fallback


LOG_SEED = """# 任务日志

引擎在每次任务结束时自动追加一行：时间 · 任务 · 对象 · 结果 · 模型 · 消耗 · 总结。
**只追加，不改写**；要补背景就在下面写「备注：…」。

| 时间 | 任务 | 对象 | 结果 | 总结 |
|---|---|---|---|---|
"""


def mods_root() -> Path | None:
    """十套题材规范的位置：环境变量 > 仓库根 > 包内附带。"""
    env = os.environ.get("SNEVOL_MODS_DIR")
    if env:
        p = Path(env).expanduser()
        if p.is_dir():
            return p
    for cand in (REPO_ROOT / "mods", PKG_DIR / "builtin_mods"):
        if cand.is_dir():
            return cand
    return None


def _find_doc(pid: str, title: str):
    for d in kb_store.list_docs(pid):
        if d.group == BUILTIN_GROUP and d.title == title:
            return d
    for d in kb_store.list_docs(pid):
        if d.title == title:
            return d
    return None


def ensure(pid: str, *, install_mods: bool = True,
           force: bool = False) -> dict[str, Any]:
    """建组 + 补文档 + 预装规范。任何一步失败都不抛，返回做成了什么。"""
    out: dict[str, Any] = {"group": BUILTIN_GROUP, "docs": [], "skills": 0,
                           "created": [], "errors": []}
    # 单元测试要一个「什么都没有」的干净项目：整块关掉，连两篇文档都不写。
    # 只关 mods 用 SNEVOL_BUILTIN_MODS=0（建书仍带必须记忆）。
    if os.environ.get("SNEVOL_BUILTIN") == "0":
        out["skipped"] = True
        return out

    try:
        groups = kb_store.group_list(pid)
        if BUILTIN_GROUP not in groups:
            # 重排：固有知识库永远第一
            kb_store.create_group(pid, BUILTIN_GROUP)
    except Exception as exc:  # noqa: BLE001
        out["errors"].append(f"建组失败：{exc}")

    for title, text, always, note in (
        (MEMORY_TITLE, _seed("memory.md", MEMORY_TEXT), True, "每章都会进上下文，只放硬设定"),
        (LOG_TITLE, _seed("log_seed.md", LOG_SEED), False, "任务结束自动追加，不用检索"),
    ):
        try:
            if _find_doc(pid, title) is None:
                doc = kb_store.create_text(
                    pid, title=title, content=text, kind="note", scope="global",
                    group=BUILTIN_GROUP, always=always, source="builtin", note=note,
                )
                out["created"].append({"id": doc.id, "title": doc.title})
            out["docs"].append(title)
        except Exception as exc:  # noqa: BLE001
            out["errors"].append(f"写《{title}》失败：{exc}")

    # 测试与压测用 SNEVOL_BUILTIN_MODS=0 关掉预装：拷 1MB 规范会拖慢建书。
    if install_mods and os.environ.get("SNEVOL_BUILTIN_MODS", "1") != "0":
        try:
            out["skills"] = _install_mods(pid, force=force)
        except Exception as exc:  # noqa: BLE001
            out["errors"].append(f"预装规范失败：{exc}")
    return out


def _install_mods(pid: str, *, force: bool = False) -> int:
    base = mods_root()
    if base is None:
        # 静默返回 0 会让「装好了」和「一套没装」长得一模一样 ——
        # 线上表现是模型完全不知道有规范可用，而接口还报正常。宁可吵。
        raise FileNotFoundError(
            "找不到题材规范目录：设 SNEVOL_MODS_DIR，或把 mods/ 放到仓库根/程序目录下")
    existing = sk_store.list_skills(pid)
    have = {s.slug for s in existing}
    # 修复模式只重装「不完整」的那些：全部重装要多写 1MB，没必要
    broken = set(_broken(pid, existing)) if force else set()
    n = 0
    for d in sorted(base.iterdir()):
        if not (d / "SKILL.md").is_file():
            continue
        # 用目录名做 slug 前缀是本目录的约定（01_xuanhuan…），但真正的 slug
        # 由 frontmatter 的 name 决定（`xuanhuan 玄幻魔法` → `xuanhuan`）。
        expect = d.name.split("_", 1)[-1]
        # 已装过就跳过 —— 除非是「修复」请求：POST /builtin 的语义是把缺的补齐。
        # 用户删掉某个包的 references 后，只读检查看不出来，跳过也修不回来。
        if any(s.startswith(expect) for s in have) and not any(
                b.startswith(expect) for b in broken):
            continue
        try:
            meta = sk_store.install(pid, str(d), builtin=True)
            # **默认不启用**：只装二进制，不占上下文。
            sk_store.set_flags(pid, meta.slug, enabled=False, auto_load=False)
            have.add(meta.slug)
            n += 1
        except Exception:  # noqa: BLE001 - 单套坏掉不该拖垮整次创建
            continue
    return n


def memory_doc(pid: str):
    return _find_doc(pid, MEMORY_TITLE)


def log_task(pid: str, *, kind: str, subject: str = "", ok: bool = True,
             summary: str = "", model: str = "", in_tokens: int = 0,
             out_tokens: int = 0, elapsed_ms: int = 0, chapter: str = "") -> bool:
    """把一次任务的收尾追加进《任务日志》。**永不抛**。

    `summary` 用 agent 自己的收尾汇报（截 240 字），不再单独调一次模型 ——
    那等于每做一件事付一次总结费，而汇报本来就写在 final 里。
    """
    try:
        doc = _find_doc(pid, LOG_TITLE)
        if doc is None:
            return False
        body = kb_store.read_text(pid, doc.id)
        row = _row(kind=kind, subject=subject, ok=ok, summary=summary,
                   model=model, in_tokens=in_tokens, out_tokens=out_tokens,
                   elapsed_ms=elapsed_ms, chapter=chapter)
        body = _append(body, row)
        kb_store.update_doc(pid, doc.id, {"content": body})
        return True
    except Exception:  # noqa: BLE001 - 记账失败不能影响已经返回给用户的结果
        return False


def _row(*, kind: str, subject: str, ok: bool, summary: str, model: str,
         in_tokens: int, out_tokens: int, elapsed_ms: int, chapter: str) -> str:
    def cell(s: str, limit: int) -> str:
        s = " ".join((s or "").split()).replace("|", "／")
        return s[:limit] + ("…" if len(s) > limit else "")

    cost = ""
    if in_tokens or out_tokens:
        cost = f"{in_tokens // 1000}kin/{out_tokens // 1000}kout"
    obj = cell(chapter or subject or "-", 28)
    tail = " · ".join(x for x in (cell(model, 24), cost,
                                  f"{elapsed_ms // 1000}s" if elapsed_ms else "") if x)
    return (f"| {datetime.now().strftime('%m-%d %H:%M')} | {cell(kind, 10)} | {obj} | "
            f"{'成功' if ok else '失败'} | {cell(summary, 140)}"
            f"{('（' + tail + '）') if tail else ''} |\n")


def _append(body: str, row: str) -> str:
    """追加一行；超上限时从头删最旧的表格行（标题与表头不动）。"""
    text = body.rstrip("\n") + "\n" + row
    lines = text.split("\n")
    rows = [i for i, ln in enumerate(lines) if ln.startswith("| ") and ln.count("|") >= 5]
    body_rows = [i for i in rows if not lines[i].startswith("| 时间 |")
                 and not set(lines[i].replace("|", "").strip()) <= {"-", " "}]
    if len(body_rows) > LOG_MAX_ROWS:
        drop = set(body_rows[: len(body_rows) - LOG_MAX_ROWS])
        lines = [ln for i, ln in enumerate(lines) if i not in drop]
    out = "\n".join(lines)
    while len(out) > LOG_MAX_CHARS:
        ls = out.split("\n")
        idx = [i for i, ln in enumerate(ls) if ln.startswith("| ") and ln.count("|") >= 5
               and not ln.startswith("| 时间 |")]
        if len(idx) <= 20:
            break
        drop = idx[0]
        ls = ls[:drop] + ls[drop + 1:]
        out = "\n".join(ls)
    return out if out.endswith("\n") else out + "\n"


def _broken(pid: str, skills) -> list[str]:
    """目录里文件数少于安装时记录的包名。空列表 = 都完整。"""
    bad: list[str] = []
    for s in skills:
        if not s.builtin:
            continue
        d = sk_store.skill_dir(pid, s.slug)
        if not (d / "SKILL.md").is_file():
            bad.append(s.slug)
            continue
        n = sum(1 for f in d.rglob("*") if f.is_file())
        if s.files and n < s.files:
            bad.append(s.slug)
    return bad


def stats(pid: str) -> dict[str, Any]:
    base = mods_root()
    skills = sk_store.list_skills(pid)
    return {
        "group": BUILTIN_GROUP,
        "memory": bool(memory_doc(pid)),
        "log": bool(_find_doc(pid, LOG_TITLE)),
        "mods_dir": str(base) if base else "",
        "mods_available": sum(1 for d in (base.iterdir() if base else [])
                              if (d / "SKILL.md").is_file()),
        "installed": len([s for s in skills if s.builtin]),
        "enabled": len([s for s in skills if s.enabled]),
        # 单套被删了分册时，只看元信息永远是 10/10 —— 按磁盘实际文件数核一遍
        "broken": _broken(pid, skills),
    }


if __name__ == "__main__":  # 手工修一本书：python -m snevol.project.builtin <pid>
    import json
    import sys

    if len(sys.argv) < 2:
        print(json.dumps(stats(""), ensure_ascii=False, indent=2))
        raise SystemExit(0)
    print(json.dumps(ensure(sys.argv[1]), ensure_ascii=False, indent=2))
