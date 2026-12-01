"""引擎入口。

启动方式约定（给 Flutter 宿主用）：
    python -m snevol.main --port 0
就绪后在 stdout 打一行 JSON 握手：
    {"event":"ready","port":51234,"token":"...","pid":1234}
宿主据此建立连接；token 用于所有 /v1 请求的 x-snevol-token 头。
"""

from __future__ import annotations

import argparse
import asyncio
import atexit
import json
import os
import secrets
import sys
import threading

import uvicorn

from .api.app import VERSION, create_app
from .llm.registry import registry
from .paths import HOME_DIR, ensure_dirs
from .project import store as project_store


def _boot_jethub() -> None:
    """内置 JetHub 侧载。

    放在后台线程：宿主冷启动要几秒（进程 + 插件挂载 + 网关绑端口），
    挡在握手前面会让界面白屏几十秒。侧载失败也只是少一家厂商，不能拖垮引擎。
    stdout 只留给握手 JSON，这里的日志一律走 stderr。
    """
    if os.environ.get("SNEVOL_JETHUB") == "0":
        return

    from .llm import jethub_sidecar

    atexit.register(jethub_sidecar.stop)

    def run() -> None:
        try:
            result = jethub_sidecar.start()
        except Exception as exc:  # noqa: BLE001 - 侧载是增强项，任何异常都不该冒出线程
            print(f"[jethub] 侧载失败：{exc}", file=sys.stderr, flush=True)
            return
        print(f"[jethub] {json.dumps(result, ensure_ascii=False)}", file=sys.stderr, flush=True)

    threading.Thread(target=run, name="jethub-sidecar", daemon=True).start()


def _boot_vendors() -> None:
    """厂商直连侧载：读 JetHub 登录留下的凭据，直接问各厂商要模型目录。

    和 JetHub 侧载并行跑：一个管"网关能不能用"，一个管"直连能不能用"，
    互不依赖。没有凭据时它会立刻返回，不会拖慢握手。
    """
    if os.environ.get("SNEVOL_VENDOR_DIRECT") == "0":
        return

    from .llm import vendor_sidecar

    def run() -> None:
        try:
            result = vendor_sidecar.start()
        except Exception as exc:  # noqa: BLE001 - 侧载异常不许冒出去
            print(f"[vendor] 直连侧载失败：{exc}", file=sys.stderr, flush=True)
            return
        print(f"[vendor] {json.dumps(result, ensure_ascii=False)}", file=sys.stderr, flush=True)

    threading.Thread(target=run, name="vendor-sidecar", daemon=True).start()


async def _serve(host: str, port: int, token: str) -> None:
    app = create_app(token)
    config = uvicorn.Config(
        app,
        host=host,
        port=port,
        log_level=os.environ.get("SNEVOL_LOG", "warning"),
        access_log=os.environ.get("SNEVOL_ACCESS_LOG") == "1",
        lifespan="on",
    )
    server = uvicorn.Server(config)
    task = asyncio.create_task(server.serve())

    while not server.started:
        if task.done():
            task.result()
            return
        await asyncio.sleep(0.02)

    actual_port = server.servers[0].sockets[0].getsockname()[1]
    handshake = {
        "event": "ready",
        "port": actual_port,
        "token": token,
        "pid": os.getpid(),
        "version": VERSION,
        "home": str(HOME_DIR),
        "providers": len(registry.all()),
    }
    print(json.dumps(handshake, ensure_ascii=False), flush=True)
    await task


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="snevol-engine")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0, help="0 表示由系统分配")
    parser.add_argument("--token", default="", help="留空则自动生成")
    args = parser.parse_args(argv)

    ensure_dirs()
    # 第一次切到 exe 同级 project/ 时，把旧运行态里的书复制过来
    project_store.ensure_projects_dir()
    # 内置 JetHub：后台拉起，不阻塞握手
    _boot_jethub()
    # 厂商直连：只读凭据 + 拉目录，同样在后台
    _boot_vendors()
    # 界面被强杀时别把引擎留成孤儿
    from .lifecycle import watch_parent

    watch_parent()
    token = args.token or secrets.token_urlsafe(24)

    try:
        asyncio.run(_serve(args.host, args.port, token))
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
