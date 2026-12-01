"""把指定进程的主窗口提到前台，只截它的矩形。用于验收截图。

用法： python scripts/shot_window.py snevol docs/shots/out.png
"""

from __future__ import annotations

import ctypes
import ctypes.wintypes as wt
import sys
import time
from pathlib import Path

# 必须声明 DPI 感知：否则 GetWindowRect 拿到的是虚拟坐标，
# 在 150% 缩放的屏上只截到窗口左上角，看起来像"布局溢出"（踩过）。
try:
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
except Exception:
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass

from PIL import ImageGrab

user32 = ctypes.windll.user32

SW_RESTORE = 9
SW_SHOW = 5


def find_window(pid: int) -> int:
    found = []

    @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
    def cb(hwnd, _):
        wpid = wt.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(wpid))
        if wpid.value == pid and user32.IsWindowVisible(hwnd):
            found.append(hwnd)
        return True

    user32.EnumWindows(cb, 0)
    return found[0] if found else 0


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: shot_window.py <process-name> <out.png> [--printwindow]")
        return 2
    name = sys.argv[1]
    out = Path(sys.argv[2])
    out.parent.mkdir(parents=True, exist_ok=True)

    if len(sys.argv) >= 4 and sys.argv[3] == "--printwindow":
        import subprocess as sp

        txt = sp.check_output(
            ["tasklist", "/FI", f"IMAGENAME eq {name}.exe", "/FO", "CSV", "/NH"],
            text=True, errors="replace",
        )
        pid = 0
        for line in txt.splitlines():
            cols = [c.strip('"') for c in line.split('","')]
            if len(cols) >= 2 and cols[1].isdigit():
                pid = int(cols[1])
                break
        if not pid:
            print(f"{name} 没在运行")
            return 1
        return print_window(pid, out)

    pid = 0
    for p in Path("/proc").iterdir() if Path("/proc").exists() else []:
        pass  # 非 Linux，走下面的 WMI-free 方式

    # 用 tasklist 找 pid（不引 psutil）
    import subprocess

    txt = subprocess.check_output(
        ["tasklist", "/FI", f"IMAGENAME eq {name}.exe", "/FO", "CSV", "/NH"],
        text=True, errors="replace",
    )
    for line in txt.splitlines():
        cols = [c.strip('"') for c in line.split('","')]
        if len(cols) >= 2 and cols[1].isdigit():
            pid = int(cols[1])
            break
    if not pid:
        print(f"{name} 没在运行")
        return 1

    hwnd = find_window(pid)
    if not hwnd:
        print(f"pid {pid} 没有可见窗口")
        return 1

    user32.ShowWindow(hwnd, SW_RESTORE)
    user32.ShowWindow(hwnd, SW_SHOW)
    user32.BringWindowToTop(hwnd)
    user32.SetForegroundWindow(hwnd)
    time.sleep(1.2)

    rect = wt.RECT()
    user32.GetWindowRect(hwnd, ctypes.byref(rect))
    box = (rect.left, rect.top, rect.right, rect.bottom)
    img = ImageGrab.grab(bbox=box, all_screens=True)
    img.save(out)
    print(f"saved {out} {img.width}x{img.height} from {box}")
    return 0


def _unused_guard() -> None:
    pass


def print_window(pid: int, out: Path) -> int:
    """用 PrintWindow(PW_RENDERFULLCONTENT) 直接向窗口要一份渲染结果。

    窗口被别的程序盖住时，屏幕截图只能拍到盖在上面的那个 —— 这个不会。
    """
    from ctypes import windll

    hwnd = find_window(pid)
    if not hwnd:
        return 1
    # PrintWindow 常拿到旧帧（这台机器上尤其明显）。先强制重画一次再要。
    RDW_INVALIDATE, RDW_UPDATENOW, RDW_ALLCHILDREN = 0x0001, 0x0100, 0x0080
    user32.RedrawWindow(hwnd, None, None,
                        RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN)
    time.sleep(0.4)
    rect = wt.RECT()
    user32.GetWindowRect(hwnd, ctypes.byref(rect))
    w, h = rect.right - rect.left, rect.bottom - rect.top

    gdi32 = windll.gdi32
    hdc = user32.GetWindowDC(hwnd)
    mem = gdi32.CreateCompatibleDC(hdc)
    bmp = gdi32.CreateCompatibleBitmap(hdc, w, h)
    gdi32.SelectObject(mem, bmp)
    ok = user32.PrintWindow(hwnd, mem, 2)  # PW_RENDERFULLCONTENT

    class BITMAPINFOHEADER(ctypes.Structure):
        _fields_ = [("biSize", wt.DWORD), ("biWidth", wt.LONG), ("biHeight", wt.LONG),
                    ("biPlanes", wt.WORD), ("biBitCount", wt.WORD),
                    ("biCompression", wt.DWORD), ("biSizeImage", wt.DWORD),
                    ("biXPelsPerMeter", wt.LONG), ("biYPelsPerMeter", wt.LONG),
                    ("biClrUsed", wt.DWORD), ("biClrImportant", wt.DWORD)]

    hdr = BITMAPINFOHEADER()
    hdr.biSize = ctypes.sizeof(BITMAPINFOHEADER)
    hdr.biWidth, hdr.biHeight = w, -h
    hdr.biPlanes, hdr.biBitCount = 1, 32
    buf = ctypes.create_string_buffer(w * h * 4)
    lines = gdi32.GetDIBits(mem, bmp, 0, h, buf, ctypes.byref(hdr), 0)
    gdi32.DeleteObject(bmp)
    gdi32.DeleteDC(mem)
    user32.ReleaseDC(hwnd, hdc)
    if not lines:
        return 1

    from PIL import Image

    img = Image.frombuffer("RGBA", (w, h), buf, "raw", "BGRA", 0, 1).convert("RGB")
    img.save(out)
    print(f"saved(printwindow={ok}) {out} {img.width}x{img.height}")
    return 0


def _printwindow_entry() -> int:
    if len(sys.argv) >= 4 and sys.argv[3] == "--printwindow":
        import subprocess as sp

        txt = sp.check_output(
            ["tasklist", "/FI", f"IMAGENAME eq {sys.argv[1]}.exe", "/FO", "CSV", "/NH"],
            text=True, errors="replace",
        )
        pid = next((int(c.strip('"')) for c in txt.splitlines()[0].split('","')
                    if c.strip('"').isdigit()), 0)
        if not pid:
            print("没在运行")
            return 1
        return print_window(pid, Path(sys.argv[2]))
    return main()


if __name__ == "__main__":
    raise SystemExit(main())
