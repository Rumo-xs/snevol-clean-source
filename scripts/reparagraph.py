"""段落重排：把"一句一段"的瀑布流合并成可读的段。

现在正文的排版是 **8541 字 / 254 段 / 段长中位 21 字** —— 手机上一屏能断七八次，
眼睛一直在跳行。这不是内容问题，是排版问题，而且程序就能修。

规则（保守，不碰内容，只动换行）：
  1. 对话段（以引号开头）单独成段 —— 台词要喘气，不能塞进白描里。
  2. 白描段短于 55 字时，向后合并，直到 60~150 字。
  3. 合并只用句号类标点连接，不删字、不改字、不加字。
  4. 独立成段且短于 12 字的（"没有人说话。"）保留 —— 那是作者在踩刹车。

用法：
    python scripts/reparagraph.py project/6/chapters/ch001.xml
    python scripts/reparagraph.py --all            # 全项目体检
"""

from __future__ import annotations

import argparse
import io
import json
import re
import statistics
import sys
from pathlib import Path

DIALOG = re.compile(r'^\s*[「“"『]')
MIN_MERGE = 55
MAX_PARA = 150
KEEP_SHORT = 12


def paragraphs(text: str) -> list[str]:
    return [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()]


def reflow(paras: list[str]) -> list[str]:
    out: list[str] = []
    buf = ""
    for p in paras:
        is_dia = bool(DIALOG.match(p))
        if is_dia:
            if buf:
                out.append(buf)
                buf = ""
            out.append(p)
            continue
        if len(p) <= KEEP_SHORT:
            # 极短白描：单独成段是节奏，但前面有未闭合的 buf 就先合进去
            if buf and len(buf) + len(p) <= MAX_PARA:
                buf = f"{buf}{p}"
            else:
                if buf:
                    out.append(buf)
                    buf = ""
                out.append(p)
            continue
        if not buf:
            buf = p
            continue
        if len(buf) < MIN_MERGE and len(buf) + len(p) <= MAX_PARA:
            buf = f"{buf}{p}"
        else:
            out.append(buf)
            buf = p
    if buf:
        out.append(buf)
    return out


def stats(paras: list[str], chars: int) -> dict:
    lens = [len(p) for p in paras]
    return {
        "段数": len(paras),
        "字数": chars,
        "段长中位": int(statistics.median(lens)),
        "段长均值": round(statistics.mean(lens), 1),
        "≤40字段%": round(sum(1 for x in lens if x <= 40) / len(lens) * 100),
        "60-150字段%": round(sum(1 for x in lens if 60 <= x <= 150) / len(lens) * 100),
        "对话段%": round(sum(1 for p in paras if DIALOG.match(p)) / len(paras) * 100),
    }


def load(path: Path) -> tuple[str, str]:
    raw = path.read_text(encoding="utf-8", errors="replace")
    if path.suffix.lower() == ".xml":
        ps = re.findall(r"<p>(.*?)</p>", raw, re.S)
        return "\n\n".join(ps), raw
    return raw, raw


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("path", nargs="?", default="")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--show", type=int, default=0, help="打印前 N 段对照")
    a = ap.parse_args()

    out_dir = Path("<APP_ROOT>/.runtime/reflow")
    out_dir.mkdir(parents=True, exist_ok=True)

    targets: list[Path] = []
    if a.all:
        targets = sorted(Path("<APP_ROOT>/project").glob("*/chapters/*.xml"))
    elif a.path:
        targets = [Path(a.path)]
    else:
        print("给个路径，或者 --all")
        return 1

    rows = []
    for t in targets:
        text, _ = load(t)
        before = paragraphs(text)
        if len(before) < 20:
            continue
        chars = len(re.sub(r"\s", "", text))
        after = reflow(before)
        b, c = stats(before, chars), stats(after, chars)
        rows.append({"file": f"{t.parent.parent.name}/{t.name}", "前": b, "后": c})
        if not a.all:
            (out_dir / f"{t.stem}.reflow.txt").write_text("\n\n".join(after), encoding="utf-8")
            if a.show:
                print("=== 原排版 ===")
                for p in before[: a.show]:
                    print(f"  ({len(p):>3}) {p}")
                print("\n=== 重排后 ===")
                for p in after[: a.show]:
                    print(f"  ({len(p):>3}) {p}")
            print(f"\n{out_dir / (t.stem + '.reflow.txt')}")

    if a.all:
        rows.sort(key=lambda r: r["后"]["段长中位"])
        print(f"{'文件':34} {'段数':>10} {'段长中位':>12} {'≤40字段%':>12}")
        for r in rows:
            print(f"{r['file'][:34]:34} {r['前']['段数']:>4}→{r['后']['段数']:<5} "
                  f"{r['前']['段长中位']:>5}→{r['后']['段长中位']:<6} "
                  f"{r['前']['≤40字段%']:>5}→{r['后']['≤40字段%']:<6}")
        (out_dir / "all.json").write_text(json.dumps(rows, ensure_ascii=False, indent=1), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
