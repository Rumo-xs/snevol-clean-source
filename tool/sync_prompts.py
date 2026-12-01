"""把提示词从唯一真相源同步进 Flutter 的 assets。

**这是构建期产物，不进版本库**（见 .gitignore 的 app/assets/prompts/）。
源码里只有 `engine_dart/prompts/zh` 一份 —— 两份必然漂移，漂了没人发现。

运行时机：`flutter build apk` / `flutter run` 之前。目录不存在时
Flutter 会直接报 "unable to find directory entry"，所以别跳过这步。

用法：
    python tool/sync_prompts.py
"""
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "engine_dart" / "prompts" / "zh"
DST = ROOT / "app" / "assets" / "prompts" / "zh"

def main() -> int:
    if not SRC.is_dir():
        print(f"找不到提示词源目录：{SRC}")
        return 1
    if DST.exists():
        shutil.rmtree(DST)
    DST.mkdir(parents=True, exist_ok=True)
    n = 0
    for f in sorted(SRC.glob("*.json")):
        shutil.copy2(f, DST / f.name)
        n += 1
    print(f"已同步 {n} 个提示词 -> {DST.relative_to(ROOT)}")
    return 0

if __name__ == "__main__":
    sys.exit(main())
