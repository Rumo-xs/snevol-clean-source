"""一键启动：检查环境 → 起引擎 → 等就绪 → 起界面。

双击 scripts/dev.bat 即可；也可以在终端里带参数跑：
    python scripts/dev.py --build          # 强制重新构建前端
    python scripts/dev.py --engine-only    # 只起引擎，方便 curl 调试
    python scripts/dev.py --inproc         # 界面走进程内 Dart 引擎（Dart 侧新功能只在这条路上）
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / "engine"
APP = ROOT / "app"
RUNTIME = ROOT / ".runtime"
VENV_PY = ENGINE / ".venv" / "Scripts" / "python.exe"
APP_EXE = APP / "build" / "windows" / "x64" / "runner" / "Debug" / "snevol.exe"

SYS_PY = Path(r"<SDK_ROOT>\python\python.exe")
FLUTTER = Path(r"<SDK_ROOT>\flutter\bin\flutter.bat")

REQUIRED = ["fastapi", "uvicorn", "httpx", "pydantic", "jsonschema", "pyyaml"]


def log(msg: str) -> None:
    print(msg, flush=True)


def ensure_console_utf8() -> None:
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


def have_deps(py: Path) -> bool:
    code = "import " + ", ".join(REQUIRED)
    result = subprocess.run([str(py), "-c", code], capture_output=True)
    return result.returncode == 0


def ensure_venv() -> Path:
    if not VENV_PY.exists():
        if not SYS_PY.exists():
            raise SystemExit(f"[x] 找不到 Python：{SYS_PY}")
        log(f"[*] 首次运行，创建虚拟环境 {VENV_PY.parent.parent}")
        subprocess.run([str(SYS_PY), "-m", "venv", str(ENGINE / ".venv")], check=True)

    if not have_deps(VENV_PY):
        log("[*] 安装引擎依赖（清华源）…")
        subprocess.run(
            [
                str(VENV_PY), "-m", "pip", "install", "-q", "--upgrade", "pip",
                "-i", "https://pypi.tuna.tsinghua.edu.cn/simple",
            ],
            check=False,
        )
        subprocess.run(
            [
                str(VENV_PY), "-m", "pip", "install", "-q", *REQUIRED,
                "-i", "https://pypi.tuna.tsinghua.edu.cn/simple",
            ],
            check=True,
        )
        log("[+] 依赖就绪")
    return VENV_PY


def port_ready(port: int, timeout: float = 0.6) -> bool:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=timeout) as r:
            return r.status == 200
    except (urllib.error.URLError, OSError):
        return False


def start_engine(py: Path, port: int, token: str) -> tuple[subprocess.Popen | None, Path]:
    RUNTIME.mkdir(parents=True, exist_ok=True)
    logfile = RUNTIME / "engine.log"

    if port_ready(port):
        log(f"[=] 引擎已在 {port} 运行，直接复用")
        return None, logfile

    env = dict(os.environ)
    env["SNEVOL_HOME"] = str(RUNTIME)
    # 和界面直接拉起引擎时保持一致：书库在仓库根的 project/
    env["SNEVOL_PROJECTS_DIR"] = str(ROOT / "project")
    (ROOT / "project").mkdir(parents=True, exist_ok=True)
    env["SNEVOL_ACCESS_LOG"] = env.get("SNEVOL_ACCESS_LOG", "1")

    handle = logfile.open("a", encoding="utf-8")
    handle.write(f"\n===== {time.strftime('%Y-%m-%d %H:%M:%S')} 启动 =====\n")
    handle.flush()

    flags = 0
    if os.name == "nt":
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)

    proc = subprocess.Popen(
        [str(py), "-m", "snevol.main", "--port", str(port), "--token", token],
        cwd=str(ENGINE),
        env=env,
        stdout=handle,
        stderr=subprocess.STDOUT,
        creationflags=flags,
    )

    deadline = time.time() + 25
    while time.time() < deadline:
        if proc.poll() is not None:
            log(f"[x] 引擎启动失败，退出码 {proc.returncode}")
            log(f"    日志：{logfile}")
            tail_log(logfile)
            raise SystemExit(1)
        if port_ready(port, 0.3):
            log(f"[+] 引擎就绪 http://127.0.0.1:{port}  pid={proc.pid}")
            return proc, logfile
        time.sleep(0.25)

    log("[x] 引擎 25 秒内没有就绪")
    tail_log(logfile)
    raise SystemExit(1)


def tail_log(path: Path, lines: int = 12) -> None:
    if not path.exists():
        return
    try:
        content = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return
    for line in content[-lines:]:
        log(f"    | {line}")


def build_app(force: bool) -> None:
    if not FLUTTER.exists():
        raise SystemExit(f"[x] 找不到 Flutter：{FLUTTER}")
    if APP_EXE.exists() and not force:
        log(f"[=] 已有构建产物，跳过构建（--build 可强制重建）")
        return
    log("[*] 构建桌面端…（首次约 40 秒）")
    result = subprocess.run(
        [str(FLUTTER), "build", "windows", "--debug"],
        cwd=str(APP),
    )
    if result.returncode != 0:
        raise SystemExit("[x] 构建失败，看上面的编译错误")


def start_app(token: str, port: int, external: bool = True) -> None:
    """启动界面。

    `external=False` 时**必须把 SNEVOL_PORT / SNEVOL_TOKEN 从环境里摘掉** ——
    界面靠这三个变量判断"要不要连外部引擎"（见 `app/lib/main.dart::_boot`）。
    留着它们就会去连 Python 引擎，于是 Dart 侧的改动一个都看不到，
    而且界面上只会显示"已连接引擎"，看不出连错的是哪一个。
    """
    if not APP_EXE.exists():
        raise SystemExit(f"[x] 找不到可执行文件：{APP_EXE}")
    log("[*] 启动界面…")
    env = {**os.environ}
    if external:
        env.update({"SNEVOL_TOKEN": token, "SNEVOL_PORT": str(port)})
    else:
        for k in ("SNEVOL_TOKEN", "SNEVOL_PORT", "SNEVOL_ENGINE_URL", "SNEVOL_ENGINE_IMPL"):
            env.pop(k, None)
        log("    进程内引擎 · 书库 project/ · 状态 .runtime/")
    subprocess.Popen([str(APP_EXE)], cwd=str(APP_EXE.parent), env=env)


def main() -> int:
    ensure_console_utf8()
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8787)
    parser.add_argument("--token", default="<DEV_TOKEN_PLACEHOLDER>")
    parser.add_argument("--build", action="store_true", help="强制重建前端")
    parser.add_argument("--engine-only", action="store_true")
    parser.add_argument("--app-only", action="store_true")
    parser.add_argument(
        "--inproc",
        action="store_true",
        help="界面用进程内 Dart 引擎（不拉 Python 引擎）；Dart 侧新功能只在这条路上生效",
    )
    args = parser.parse_args()

    log("Snevol 启动器")
    log(f"  仓库   {ROOT}")
    log(f"  运行态 {RUNTIME}")

    if args.inproc:
        # **不启 Python 引擎，也不给界面任何"外部引擎"的线索。**
        #
        # 两条路的差别不是性能，是**功能集**：剧情程式（plan_plot）、
        # 导演工具面这些都只在 Dart 引擎里。走 dev.py 的默认路径（Python 引擎）
        # 时用户会以为"改了没生效"，其实是连的是另一个引擎。
        log("[*] 进程内引擎模式：跳过 Python 引擎")
        build_app(args.build)
        start_app("", 0, external=False)
        log("[+] 完成（进程内引擎，无端口/token）")
        return 0

    if not args.app_only:
        py = ensure_venv()
        start_engine(py, args.port, args.token)
    if args.engine_only:
        log("[+] 引擎已后台运行，日志：.runtime/engine.log")
        log("    停止：taskkill /IM python.exe /F  或关掉本窗口后按需清理")
        return 0

    build_app(args.build)
    start_app(args.token, args.port)
    log("[+] 完成。引擎日志：.runtime/engine.log")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
