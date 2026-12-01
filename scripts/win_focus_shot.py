"""把某个进程的主窗口提到前台并截图（Windows）。

用法:
    python scripts/win_focus_shot.py "Trae CN" out.png [--no-focus]

为什么要单独写：PrintWindow 对 Electron 窗口经常返回旧帧，
提前台 + 短暂等待 + RedrawWindow 之后再抓，成功率明显高。
"""

import ctypes
import sys
import time
from ctypes import wintypes

from PIL import ImageGrab

try:
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
except Exception:
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass

user32 = ctypes.windll.user32
gdi32 = ctypes.windll.gdi32

SW_RESTORE = 9
RDW_INVALIDATE, RDW_UPDATENOW, RDW_ALLCHILDREN = 0x0001, 0x0100, 0x0080


def find_window(name_part: str):
    """按标题或进程名找第一个可见的顶层窗口，返回 (hwnd, title, pid)。"""
    found = []

    @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    def cb(hwnd, _):
        if not user32.IsWindowVisible(hwnd):
            return True
        n = user32.GetWindowTextLengthW(hwnd)
        if n == 0:
            return True
        buf = ctypes.create_unicode_buffer(n + 1)
        user32.GetWindowTextW(hwnd, buf, n + 1)
        title = buf.value
        pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if name_part.lower() in title.lower():
            found.append((hwnd, title, pid.value, 0))
            return False
        return True

    user32.EnumWindows(cb, 0)
    if found:
        return found[0][:3]

    # 标题里没有就按进程名找（Electron 的标题常常就是文件名）
    import subprocess
    out = subprocess.check_output(
        ["tasklist", "/FO", "CSV"], creationflags=0x08000000
    ).decode("gbk", "ignore")
    pids = set()
    for line in out.splitlines()[1:]:
        parts = [p.strip('"') for p in line.split('","')]
        if len(parts) >= 2 and name_part.lower() in parts[0].lower():
            pids.add(int(parts[1]))

    @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    def cb2(hwnd, _):
        if not user32.IsWindowVisible(hwnd):
            return True
        pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value in pids:
            n = user32.GetWindowTextLengthW(hwnd)
            buf = ctypes.create_unicode_buffer(n + 1)
            user32.GetWindowTextW(hwnd, buf, n + 1)
            rect = wintypes.RECT()
            user32.GetWindowRect(hwnd, ctypes.byref(rect))
            # 只要够大的窗口，跳过工具条/隐藏窗
            if rect.right - rect.left > 400 and rect.bottom - rect.top > 300:
                found.append((hwnd, buf.value or parts[0], pid.value, 0))
                return False
        return True

    user32.EnumWindows(cb2, 0)
    return found[0][:3] if found else None


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    name, out = sys.argv[1], sys.argv[2]
    focus = "--no-focus" not in sys.argv

    hit = find_window(name)
    if not hit:
        print(f"没找到窗口: {name}")
        return 1
    hwnd, title, pid = hit
    print(f"hwnd={hwnd} pid={pid} title={title!r}")

    if focus:
        # 只在最小化时还原。无条件 ShowWindow(SW_RESTORE) 会把最大化的窗口缩小
        if user32.IsIconic(hwnd):
            user32.ShowWindow(hwnd, SW_RESTORE)
        user32.SetForegroundWindow(hwnd)
        time.sleep(0.6)
    user32.RedrawWindow(hwnd, None, None,
                        RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN)
    time.sleep(0.5)

    rect = wintypes.RECT()
    user32.GetWindowRect(hwnd, ctypes.byref(rect))
    box = (rect.left, rect.top, rect.right, rect.bottom)
    ImageGrab.grab(bbox=box, all_screens=True).save(out)
    print(f"saved {out} {box[2]-box[0]}x{box[3]-box[1]} from {box}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
