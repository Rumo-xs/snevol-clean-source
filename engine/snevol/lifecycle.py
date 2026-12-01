"""父进程看护：界面被强杀时，引擎不能变成孤儿继续跑。

正常关窗时界面会 kill 子进程；但任务管理器强杀、崩溃、注销都绕过那条路径，
留下一个还在跑、还占着书库的引擎 —— 下次启动又会拉起第二个，两个进程写同一本书。

启动器会传 SNEVOL_PARENT_PID。这里开一个守护线程等父进程句柄，父进程一没就退出。
"""

from __future__ import annotations

import os
import threading


def watch_parent() -> None:
    pid = int(os.environ.get("SNEVOL_PARENT_PID") or 0)
    if pid <= 0 or pid == os.getpid():
        return

    if os.name == "nt":
        _watch_windows(pid)
    else:
        _watch_posix(pid)


def _watch_windows(pid: int) -> None:
    import ctypes

    SYNCHRONIZE = 0x00100000
    INFINITE = 0xFFFFFFFF
    kernel32 = ctypes.windll.kernel32
    handle = kernel32.OpenProcess(SYNCHRONIZE, False, pid)
    if not handle:
        return

    def run() -> None:
        kernel32.WaitForSingleObject(handle, INFINITE)
        # 父进程没了：直接退。项目写入都是临时文件 + 原子替换，不会留半截文件。
        os._exit(0)

    threading.Thread(target=run, name="parent-watch", daemon=True).start()


def _watch_posix(pid: int) -> None:
    import time

    def run() -> None:
        while True:
            time.sleep(2.0)
            try:
                os.kill(pid, 0)
            except OSError:
                os._exit(0)

    threading.Thread(target=run, name="parent-watch", daemon=True).start()
