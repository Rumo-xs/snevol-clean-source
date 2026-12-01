"""往窗口里送鼠标/键盘：点击、粘贴、按键。

用法:
    python scripts/win_input.py focus "Trae CN"
    python scripts/win_input.py click 1137 643
    python scripts/win_input.py paste "要输入的文本"
    python scripts/win_input.py key enter|esc|tab|ctrl+a|ctrl+v

为什么粘贴走剪贴板：中文逐字符发 KEYEVENTF_UNICODE 在 Electron 输入框里会丢字，
也会触发它自己的联想。剪贴板 + Ctrl+V 最稳。
"""

import ctypes
import sys
import time
from ctypes import wintypes

# 必须先声明 DPI 感知：否则 SetCursorPos 收到的是"虚拟坐标"，
# 在 150% 缩放的屏上会整体偏移 1.5 倍（踩过）。
try:
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
except Exception:
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass

user32 = ctypes.windll.user32
kernel32 = ctypes.windll.kernel32

VK = {
    "enter": 0x0D, "esc": 0x1B, "tab": 0x09, "space": 0x20,
    "back": 0x08, "del": 0x2E,
    "a": 0x41, "c": 0x43, "v": 0x56, "x": 0x58, "s": 0x53,
    "up": 0x26, "down": 0x28, "left": 0x25, "right": 0x27,
    "ctrl": 0x11, "shift": 0x10, "alt": 0x12,
}
CTRL, SHIFT, ALT = 0x11, 0x10, 0x12


def click(x: int, y: int):
    user32.SetCursorPos(int(x), int(y))
    time.sleep(0.12)
    user32.mouse_event(0x0002, 0, 0, 0, 0)   # LEFTDOWN
    time.sleep(0.05)
    user32.mouse_event(0x0004, 0, 0, 0, 0)   # LEFTUP
    time.sleep(0.2)


def _key(vk: int, up: bool = False):
    user32.keybd_event(vk, 0, 0x0002 if up else 0, 0)


def key(combo: str):
    parts = [p.strip().lower() for p in combo.split("+")]
    mods = [VK[p] for p in parts[:-1]]
    vk = VK[parts[-1]]
    for m in mods:
        _key(m)
        time.sleep(0.03)
    _key(vk)
    time.sleep(0.03)
    _key(vk, up=True)
    for m in reversed(mods):
        _key(m, up=True)
        time.sleep(0.03)
    time.sleep(0.15)


def set_clipboard(text: str):
    """直接写 CF_UNICODETEXT，不依赖 PowerShell（会被安全策略拦）。"""
    CF_UNICODETEXT, GMEM_MOVEABLE = 13, 0x0002
    # 64 位下句柄必须声明成 c_void_p，否则 ctypes 会把指针截成 32 位 → 写入 0x0 崩溃
    kernel32.GlobalAlloc.restype = ctypes.c_void_p
    kernel32.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
    user32.SetClipboardData.restype = ctypes.c_void_p
    user32.SetClipboardData.argtypes = [wintypes.UINT, ctypes.c_void_p]
    user32.OpenClipboard.argtypes = [ctypes.c_void_p]

    data = text.encode("utf-16-le") + b"\x00\x00"
    if not user32.OpenClipboard(None):
        raise RuntimeError("打不开剪贴板")
    try:
        user32.EmptyClipboard()
        h = kernel32.GlobalAlloc(GMEM_MOVEABLE, len(data))
        ptr = kernel32.GlobalLock(h)
        if not ptr:
            raise RuntimeError("GlobalLock 失败")
        ctypes.memmove(ptr, data, len(data))
        kernel32.GlobalUnlock(h)
        user32.SetClipboardData(CF_UNICODETEXT, h)
    finally:
        user32.CloseClipboard()


def paste(text: str):
    set_clipboard(text)
    time.sleep(0.12)
    key("ctrl+v")
    time.sleep(0.35)


def focus(name: str):
    import win_focus_shot
    hit = win_focus_shot.find_window(name)
    if not hit:
        print(f"没找到 {name}")
        return 1
    hwnd = hit[0]
    user32.ShowWindow(hwnd, 9)
    user32.SetForegroundWindow(hwnd)
    time.sleep(0.6)
    print(f"focused hwnd={hwnd}")
    return 0


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    cmd = sys.argv[1]
    if cmd == "click":
        click(int(sys.argv[2]), int(sys.argv[3]))
        print(f"clicked {sys.argv[2]},{sys.argv[3]}")
    elif cmd == "paste":
        paste(sys.argv[2])
        print("pasted")
    elif cmd == "key":
        key(sys.argv[2])
        print("key", sys.argv[2])
    elif cmd == "focus":
        return focus(sys.argv[2])
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
