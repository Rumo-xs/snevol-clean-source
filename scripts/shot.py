"""截取当前屏幕并缩放保存。用于验收截图，不参与运行时。

用法： python scripts/shot.py docs/shots/p0-studio.png
"""

from __future__ import annotations

import sys
from pathlib import Path

from PIL import ImageGrab

TARGET_WIDTH = 1600


def main() -> int:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "docs/shots/shot.png")
    out.parent.mkdir(parents=True, exist_ok=True)

    img = ImageGrab.grab()
    ratio = TARGET_WIDTH / img.width
    resized = img.resize((TARGET_WIDTH, int(img.height * ratio)), resample=3)
    resized.save(out)
    print(f"saved {out} {resized.width}x{resized.height} (screen {img.width}x{img.height})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
