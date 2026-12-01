# 溢出高危模式守卫：扫 app/lib，检测「数据驱动的裸 Text 放进 Row」。
#
# 跑法：python tool/check_overflow_patterns.py
#
# 为什么需要：2026-11-20 用户截图里两处黄黑斜纹（PageHeader trailing、
# 子代理卡片），逐段人工审又找出 10 条同类。这类问题 `dart analyze`
# 抓不到，只有跑起来在特定宽度才现形。这个脚本把「已知高危形态」
# 变成提交前能跑的检查，比事后看图强。
#
# 口径（刻意保守，只报高危，不追求零误报）：
#   - 一个 Row(...) 块里出现 `Text(` 且含插值（${...}）或来自变量的纯标识符，
#     但整个块里没有 Expanded / Flexible / FittedBox / ConstrainedBox / ellipsis
#   - 排除注释行、纯常量文案、已有 maxLines+overflow 的行
from __future__ import annotations

import io
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent / "app" / "lib"
GUARDS = ("Expanded", "Flexible", "FittedBox", "ConstrainedBox", "TextOverflow")
DATA_HINT = re.compile(r"\$\{|state\.|\br\.|\bp\.|\bw\.|widget\.|\bs\.|\bt\.")


def scan_file(path: pathlib.Path) -> list[tuple[int, str]]:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    hits: list[tuple[int, str]] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if not re.search(r"\bRow\s*\(", line):
            i += 1
            continue
        # 抓这个 Row 的块（粗略括号配平）
        depth = 0
        block: list[str] = []
        while i < len(lines) and len(block) < 90:
            block.append(lines[i])
            depth += lines[i].count("(") - lines[i].count(")")
            i += 1
            if depth <= 0 and len(block) > 1:
                break
        text = "\n".join(block)
        if any(g in text for g in GUARDS):
            continue
        # 只看带数据插值的 Text
        for n, bl in enumerate(block):
            stripped = bl.strip()
            if stripped.startswith("//") or not stripped.startswith("Text("):
                continue
            if DATA_HINT.search(stripped):
                hits.append((i - len(block) + n + 1, stripped[:110]))
        i = max(i, 1)
    return hits


def main() -> int:
    total = 0
    for path in sorted(ROOT.rglob("*.dart")):
        if "/mobile/" in str(path).replace("\\", "/"):
            continue
        hits = scan_file(path)
        if not hits:
            continue
        rel = path.relative_to(ROOT.parent.parent)
        for line, text in hits:
            print(f"{rel}:{line}: {text}")
            total += 1
    if total == 0:
        print("高危裸 Text 扫描：0 处")
        return 0
    print(f"\n高危裸 Text：{total} 处（上列需人工确认；真高危就用 Flexible+ellipsis）")
    return 0  # 只报警不阻断，避免误报卡住开发


if __name__ == "__main__":
    sys.exit(main())
