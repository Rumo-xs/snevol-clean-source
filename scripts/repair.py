"""数据修复：清理悬空引用、补建缺失角色、重算字数。

不是自动跑的 —— 命令行手动执行，先看报告再决定是否 apply。
    python scripts/repair.py            # 只检查
    python scripts/repair.py --apply    # 真的改
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
os.environ.setdefault("SNEVOL_HOME", str(ROOT / ".runtime"))
sys.path.insert(0, str(ROOT / "engine"))

from snevol.project import store  # noqa: E402
from snevol.project.absorb import GENERIC, _alias_of  # noqa: E402


def check(pid: str, apply: bool) -> list[str]:
    from snevol.project.store import Character

    proj = store.get(pid)
    if proj is None:
        return [f"{pid}: 读不出"]

    out: list[str] = []
    ch_ids = {c.id for c in proj.chapters}
    char_ids = {c.id for c in proj.characters}
    char_names = {c.name for c in proj.characters}

    with store.transaction(pid) as p:
        # 1. 字数与磁盘不符
        for c in p.chapters:
            path = store.chapter_path(pid, c.id)
            if not path.exists():
                if c.words > 0:
                    out.append(f"{c.id}: 记录 {c.words} 字但文件不存在")
                    if apply:
                        c.words = 0
                continue
            actual = len(re.sub(r"\s", "", path.read_text(encoding="utf-8", errors="replace")))
            if abs(actual - c.words) > 5:
                out.append(f"{c.id}: 字数 {c.words} → {actual}")
                if apply:
                    c.words = actual

        # 2. cast 里的悬空 id
        for c in p.chapters:
            bad = [x for x in c.cast if x not in char_ids]
            if bad:
                out.append(f"{c.id}: cast 悬空 {bad}")
                if apply:
                    c.cast = [x for x in c.cast if x in char_ids]

        # 3. 状态里的角色不在角色卡 → 补建（历史状态是事实，不该删）
        seen: set[str] = set()
        for st in p.states:
            nm = (st.character or "").strip()
            if not nm or nm in char_names or nm in seen or nm in GENERIC:
                continue
            seen.add(nm)
            alias = _alias_of(p, nm)
            if alias is not None:
                out.append(f"状态角色「{nm}」并入 {alias.name} 的别名")
                continue
            out.append(f"状态角色「{nm}」缺档 → 补建")
            if apply:
                n = len(p.characters) + 1
                cid = f"c{n}"
                while cid in char_ids:
                    n += 1
                    cid = f"c{n}"
                p.characters.append(Character(
                    id=cid, name=nm, role="龙套",
                    desc=(st.desc or f"{st.chapter} 登场的角色")[:120],
                    first_chapter=st.chapter,
                    status=st.condition[:40], location=st.location[:40],
                ))
                char_ids.add(cid)
                char_names.add(nm)

        # 4. 事实引用了不存在的章
        for f in p.facts:
            if f.chapter and f.chapter not in ch_ids:
                out.append(f"事实 {f.key} 引用了不存在的章 {f.chapter}")
                # 不修：事实的价值在内容，章节引用错了可以留着，靠人判断

        # 5. 回填内容指纹。老项目没有指纹，就检测不出「改了正文但没重抽」
        #    把现有 facts/states 的 source_hash 一并设成当前值 —— 假设它们
        #    是从现在这一版抽的。之后正文再改，就能比出来了。
        backfilled = 0
        for c in p.chapters:
            if c.content_hash:
                continue
            path = store.chapter_path(pid, c.id)
            if not path.exists():
                continue
            h = store.content_hash(path.read_text(encoding="utf-8", errors="replace"))
            out.append(f"{c.id}: 无指纹 → 回填 {h}")
            backfilled += 1
            if apply:
                c.content_hash = h
                for f in p.facts:
                    if f.chapter == c.id and not f.source_hash:
                        f.source_hash = h
                for st in p.states:
                    if st.chapter == c.id and not st.source_hash:
                        st.source_hash = h

        # 6. 伏笔 due 指向未来章节属于正常（还没写到），只报告不修
    return out


def main() -> int:
    apply = "--apply" in sys.argv
    only = next((a for a in sys.argv[1:] if not a.startswith("--")), "")

    total = 0
    for d in sorted(store.PROJECTS_DIR.iterdir()):
        if not d.is_dir():
            continue
        if only and d.name != only:
            continue
        findings = check(d.name, apply)
        if not findings:
            continue
        total += len(findings)
        print(f"\n=== {d.name} {'（已修复）' if apply else '（仅检查）'} ===")
        for f in findings:
            print(f"  {f}")

    print(f"\n共 {total} 处。" + ("已应用修复。" if apply else "加 --apply 执行修复。"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
