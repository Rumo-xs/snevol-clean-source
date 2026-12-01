"""JetHub 宿主的发现与拉起：只回答"从哪起、怎么起、怎么收"。

单独成一个模块是为了让 `jethub_sidecar` 专心做目录同步与就绪门 ——
宿主发现这段有一堆路径与环境变量分支，混在一起会把侧载推到 300 行以上。

启动顺序按可靠性而不是按新旧：

1. `build/main.cjs` + node —— **优先**。`llm.stream` 补丁只写在这份 bundle 里
   （`src/` 没有）；2026-10-30 实测流式、非流式都正常。main.cjs 是双模的
   （`sea.isSea()` 判根目录与 UI 资源），所以能直接用 node 跑。
2. `<root>/jethub-gw.exe` —— 若有人把补丁重打成 SEA 就用它。
3. `<root>/jethub.exe` —— 兜底。10-12 那份产物的 llm 桩没有 `stream`，
   网关一收 chat 就 `options.llm.stream is not a function`，只能列模型。
"""

from __future__ import annotations

import os
import shutil
import subprocess
import time
from pathlib import Path

from ..paths import LOG_DIR, REPO_ROOT, ensure_dirs

# 仓库内副本优先；没有就用现役宿主（用户指定）。
HARNESS_ROOT = Path("<HARNESS_ROOT>/1/jethub")

def root() -> Path:
    """宿主目录：env → 仓库内 → HARNESS_ROOT。"""
    env = os.environ.get("SNEVOL_JETHUB_ROOT", "").strip()
    if env:
        return Path(env).expanduser()
    repo = REPO_ROOT / "jethub"
    if (repo / "data").is_dir() or (repo / "build" / "main.cjs").exists():
        return repo
    return HARNESS_ROOT


def key_file() -> Path:
    return root() / "data" / "openai-gateway" / "api-key"


def read_key() -> str:
    try:
        return key_file().read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def node_exe() -> str:
    """node 路径：env → PATH → WorkBuddy 托管 node → 系统安装。"""
    env = os.environ.get("SNEVOL_NODE", "").strip()
    if env:
        return env
    found = shutil.which("node")
    if found:
        return found
    managed = Path.home() / ".workbuddy" / "binaries" / "node" / "versions"
    if managed.is_dir():
        versions = sorted(managed.glob("*/node.exe"), reverse=True)
        if versions:
            return str(versions[0])
    for guess in (
        r"C:\Program Files\nodejs\node.exe",
        r"C:\Program Files (x86)\nodejs\node.exe",
    ):
        if Path(guess).exists():
            return guess
    return ""


def launch_target() -> tuple[str, list[str]] | None:
    """返回 (说明, 命令行)；拿不到可用宿主时返回 None。"""
    base = root()
    bundle = base / "build" / "main.cjs"
    node = node_exe()
    if bundle.exists() and node:
        return "node+build/main.cjs", [node, str(bundle)]
    for name in ("jethub-gw.exe", "jethub.exe"):
        exe = base / name
        if exe.exists():
            return name, [str(exe)]
    return None


def spawn(command: list[str], label: str, rpc_port: int, gw_port: int) -> subprocess.Popen:
    """拉起宿主。日志追加到 logs/jethub.log，不弹控制台窗口。"""
    env = dict(os.environ)
    env["JETHUB_PORT"] = str(rpc_port)
    env["DSH_OPENAI_GATEWAY_ENABLED"] = "1"
    env["DSH_OPENAI_GATEWAY_PORT"] = str(gw_port)
    ensure_dirs()
    log_path = LOG_DIR / "jethub.log"
    log = open(log_path, "ab", buffering=0)
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0
    log.write(f"\n===== {time.strftime('%Y-%m-%d %H:%M:%S')} start {label} =====\n".encode())
    return subprocess.Popen(
        command,
        cwd=str(root()),
        env=env,
        stdout=log,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        creationflags=flags,
    )


def kill_tree(proc: subprocess.Popen) -> None:
    """回收自己拉起的宿主。node 宿主会派生工作进程，所以要 /T。"""
    if proc.poll() is not None:
        return
    try:
        if os.name == "nt":
            subprocess.run(
                ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        else:
            proc.terminate()
        proc.wait(timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        pass
