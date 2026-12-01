"""本机文件选择。

Flutter 侧没有引入文件选择插件：Windows 上带插件的构建要求开启「开发者模式」
（symlink 支持），这台机器没开，加插件会直接构建失败。与其为了一个对话框改系统设置，
不如让引擎开一个原生对话框 —— 反正引擎和界面本来就跑在同一台机器上。

失败时返回 {ok:false, error}，前端降级为手填路径。绝不因为选不了文件就卡住整条链路。
"""

from __future__ import annotations

import asyncio
import json
import subprocess
import sys
from typing import Any, Callable

from fastapi import APIRouter, Depends
from pydantic import BaseModel

_DIALOG = r"""
import json, sys
try:
    import tkinter as tk
    from tkinter import filedialog
except Exception as exc:
    print(json.dumps({"ok": False, "error": "tkinter 不可用: %s" % exc}))
    raise SystemExit(0)

mode = sys.argv[1] if len(sys.argv) > 1 else "files"
title = sys.argv[2] if len(sys.argv) > 2 else ""
raw = sys.argv[3] if len(sys.argv) > 3 else "[]"
try:
    types = [tuple(x) for x in json.loads(raw)]
except Exception:
    types = [("所有文件", "*.*")]

root = tk.Tk()
root.withdraw()
try:
    root.attributes("-topmost", True)
except Exception:
    pass
root.update()
paths = []
if mode == "dir":
    picked = filedialog.askdirectory(parent=root, title=title or "选择目录", mustexist=True)
    if picked:
        paths = [picked]
else:
    picked = filedialog.askopenfilenames(parent=root, title=title or "选择文件",
                                         filetypes=types or [("所有文件", "*.*")])
    paths = list(picked or [])
root.destroy()
print(json.dumps({"ok": True, "paths": paths, "canceled": not paths}, ensure_ascii=False))
"""


class PickReq(BaseModel):
    mode: str = "files"        # files | dir
    title: str = ""
    filter: str = "doc"        # doc | any


class PickResp(BaseModel):
    ok: bool
    paths: list[str] = []
    canceled: bool = False
    error: str = ""


def _run(mode: str, title: str, kinds: str) -> dict[str, Any]:
    if sys.platform != "win32":
        return {"ok": False, "paths": [], "canceled": False,
                "error": "当前系统未实现原生选择框，请手填路径"}
    if kinds == "any":
        types = [["所有文件", "*.*"]]
    else:
        types = [["支持的文档", "*.txt *.md *.markdown *.docx *.epub *.html *.htm"],
                 ["所有文件", "*.*"]]

    flags = 0
    if hasattr(subprocess, "CREATE_NO_WINDOW"):
        flags = subprocess.CREATE_NO_WINDOW  # 不额外闪一个控制台

    try:
        proc = subprocess.run(
            [sys.executable, "-c", _DIALOG, mode,
             title or ("选择目录" if mode == "dir" else "选择要导入的文档"),
             json.dumps(types, ensure_ascii=False)],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=600, creationflags=flags,
        )
    except subprocess.TimeoutExpired:
        return {"ok": False, "paths": [], "canceled": False, "error": "选择窗口超时"}
    except OSError as exc:
        return {"ok": False, "paths": [], "canceled": False, "error": f"无法打开选择框：{exc}"}

    for line in reversed((proc.stdout or "").strip().splitlines()):
        try:
            data = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(data, dict):
            return {"ok": bool(data.get("ok")), "paths": list(data.get("paths") or []),
                    "canceled": bool(data.get("canceled")),
                    "error": str(data.get("error") or "")}
    return {"ok": False, "paths": [], "canceled": False,
            "error": (proc.stderr or "选择框没有返回结果").strip()[:300]}


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.post("/v1/system/pick", response_model=PickResp)
    async def pick(body: PickReq) -> dict[str, Any]:
        # 对话框会阻塞到用户操作完，必须放线程里，否则整个引擎一起卡住
        return await asyncio.to_thread(_run, body.mode, body.title, body.filter)

    @router.get("/v1/system/integrity")
    async def integrity_scan() -> dict[str, Any]:
        """全库体检：目录里记的书 vs 盘上实际的文件。只读。"""
        from ..project import integrity as integrity_mod

        return await asyncio.to_thread(integrity_mod.scan)

    @router.post("/v1/system/integrity/repair")
    async def integrity_repair() -> dict[str, Any]:
        """按体检结果修复。孤儿正文只挪不删，缺的正文建空文件（原内容不可恢复）。"""
        from ..project import integrity as integrity_mod

        return await asyncio.to_thread(integrity_mod.repair)

    @router.get("/v1/system/jobs")
    async def system_jobs() -> dict[str, Any]:
        """后台回落任务的可观测面：几个在跑、跑了多久、最近错在哪。"""
        from ..project import jobs as jobs_mod

        return {"ok": True, **jobs_mod.stats()}

    return router
