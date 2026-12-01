"""jethub 内置侧载：把 JetHub 宿主当成引擎的子进程拉起，暴露成一家厂商。

为什么不是"配一个 base_url"就完事：JetHub 的 OpenAI 兼容网关默认不监听，
必须带 `DSH_OPENAI_GATEWAY_ENABLED=1` 启动；密钥也不是环境变量，而是它自己
写在 `<root>/data/openai-gateway/api-key` 里的随机串。所以这里做三件事：

1. **拉起 / 复用** —— 端口已被实例占着就复用，不重复起进程（怎么起见 jethub_host）；
2. **注入密钥** —— 读它的 api-key 塞进 `JETHUB_API_KEY`，厂商声明只引用这个键；
3. **同步目录** —— `GET /v1/models` 全量写进用户层厂商文件，并按渠道/模型名
   推断能力标签与上下文窗口。静态写死目录会随账号变化过期。

生命周期绑引擎：引擎退出时只回收**自己拉起的**那个实例，不碰用户手开的那份。
"""

from __future__ import annotations

import json
import os
import time
import urllib.error
import urllib.request

from ..paths import HOME_DIR
from . import jethub_host as host
from .model_limits import limits as _model_limits

# Snevol 自用端口，避开 JetHub 自己的 8420 / 用户手开的实例。
RPC_PORT = int(os.environ.get("SNEVOL_JETHUB_RPC_PORT") or 8471)
GW_PORT = int(os.environ.get("SNEVOL_JETHUB_GW_PORT") or 8472)

PROVIDER_ID = "jethub"
KEY_ENV = "JETHUB_API_KEY"

# 实测支持 function calling 的渠道（README 里点名过的那几家）。
TOOL_PROVIDERS = {"buddy", "workbuddy", "codearts"}

# 不往这里收的渠道：`workbuddy/*` 是 WorkBuddy 国际版，本机实测逐条 400
# `request illegal`（账号/渠道状态，不是接线问题），收进来只会成为必败候选。
# `buddy/*`（国内版）保留 —— 它就是用户正在用的那批（preferences.json 里
# `jethub/buddy/glm-5.3` 等三处引用），换门会让已选配置失效。
EXCLUDED_PROVIDERS = {"workbuddy"}

# 名字里带这些字样的渠道，模型基本都能吃长文与结构化输出。
_LONG_FORM_HINTS = ("kimi", "glm", "qwen", "deepseek", "gpt", "claude", "hy", "minimax", "mimo", "step")

_process = None  # subprocess.Popen | None
_started = False


def _base(port: int) -> str:
    return f"http://127.0.0.1:{port}"


def _http_get(url: str, key: str = "", timeout: float = 2.0):
    req = urllib.request.Request(url)
    if key:
        req.add_header("authorization", f"Bearer {key}")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _serving(port: int, key: str = "") -> bool:
    """端口上有没有一个**能列模型**的网关（不只是端口被占）。"""
    try:
        data = _http_get(f"{_base(port)}/v1/models", key)
        return isinstance(data.get("data"), list)
    except (urllib.error.URLError, OSError, ValueError, json.JSONDecodeError):
        return False


def _wait_ready(proc, key_ref: list[str], timeout: float = 40.0) -> bool:
    """等网关真的能应答。宿主先起 RPC，网关要等插件挂完才绑端口。"""
    deadline = time.time() + timeout
    while time.time() < deadline:
        key = host.read_key()
        if key and _serving(GW_PORT, key):
            key_ref[:] = [key]
            return True
        if proc is not None and proc.poll() is not None:
            return False
        time.sleep(0.4)
    return False


def _infer_caps(provider: str, model_id: str, item: dict) -> list[str]:
    name = f"{provider}/{model_id}".lower()
    caps = ["chat"]
    if any(h in name for h in _LONG_FORM_HINTS):
        caps += ["long_form", "json"]
    if provider in TOOL_PROVIDERS:
        caps.append("tools")
    # 以前只按名字里有没有 think/reasoning 判断，buddy/hy3 这类真会吐
    # reasoning_content 的模型全被漏标，于是"要思维链"的请求永远选不到它们。
    if isinstance(item.get("reasoning"), dict) or "think" in name or "reasoning" in name:
        caps.append("reasoning")
    return caps


def _quality(provider: str) -> dict[str, int]:
    """路由打分用的主观质量分。账号制渠道的模型版本新，给 4；其余 3。

    拿不到真实评测，就别编细分数 —— 四维同值，只用来区分渠道档次。
    """
    base = 4 if provider in TOOL_PROVIDERS else 3
    return {key: base for key in ("long_form", "prose", "json", "planning")}


def _post_rpc(method: str, payload: dict, timeout: float = 8.0) -> dict:
    """同步版 RPC（侧载跑在后台线程里，不值得为此拉起一个事件循环）。"""
    body = json.dumps(
        {
            "type": "client-request",
            "rpcId": f"sidecar-{os.getpid()}-{time.time_ns()}",
            "method": "jet-hub",
            "payload": {"method": method, "payload": payload},
        },
        ensure_ascii=False,
    ).encode("utf-8")
    req = urllib.request.Request(
        f"{_base(RPC_PORT)}/api/jet-hub", data=body,
        headers={"content-type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        doc = json.loads(resp.read().decode("utf-8"))
    result = doc.get("result") or {}
    return result.get("value") if result.get("ok") else {}


def _channels_with_accounts(providers: set[str]) -> set[str] | None:
    """哪些渠道当前有账号。读不到返回 None —— 读不到时**不要**把所有模型判死。"""
    if not providers:
        return set()
    try:
        value = _post_rpc("provider.status", {"providers": sorted(providers)})
    except (urllib.error.URLError, OSError, ValueError, json.JSONDecodeError):
        return None
    statuses = value.get("statuses") if isinstance(value, dict) else None
    if not isinstance(statuses, dict):
        return None
    return {
        pid for pid, st in statuses.items()
        if int(((st or {}).get("accounts") or {}).get("total") or 0) > 0
    }


def _sync_catalog(key: str) -> int:
    """把 /v1/models 全量写进用户层厂商文件。返回模型条数。

    顺手读一次 `provider.status`：**没有账号的渠道，它导出的模型一律标 deprecated**。
    目录(196 条)来自宿主的静态模型表，跟"这个渠道现在有没有登录账号"是两回事 ——
    清空账号后如果不拦，零价的死渠道会是候选里分最高的一批，每次请求先白撞。
    标 deprecated 而不是删掉：显式点名 `jethub/buddy/xxx` 的老配置仍然能解析。
    """
    data = _http_get(f"{_base(GW_PORT)}/v1/models", key, timeout=15.0)
    items = [it for it in (data.get("data") or []) if isinstance(it, dict)]
    owners = {
        str(it.get("owned_by") or str(it.get("id") or "").split("/")[0])
        for it in items
    } - EXCLUDED_PROVIDERS
    alive = _channels_with_accounts(owners)

    models = []
    for item in items:
        model_id = str(item.get("id") or "").strip()
        if not model_id:
            continue
        provider = str(item.get("owned_by") or model_id.split("/")[0])
        if provider in EXCLUDED_PROVIDERS:
            continue
        short = model_id.split("/", 1)[1] if "/" in model_id else model_id
        ctx_in, ctx_out = _model_limits(short)
        models.append(
            {
                "id": model_id,
                "api_id": model_id,
                "label": str(item.get("name") or short),
                "ctx_in": ctx_in,
                "ctx_out": ctx_out,
                "caps": _infer_caps(provider, short, item),
                "price": {"input": 0.0, "output": 0.0, "cached_input": 0.0},
                "quality": _quality(provider),
                # 渠道没账号（刚清空、或登录过期）时，这批模型只保留可解析性
                "deprecated": alive is not None and provider not in alive,
            }
        )
    spec = {
        "id": PROVIDER_ID,
        "label": "JetHub（内置）",
        "protocol": "openai",
        "base_url": f"{_base(GW_PORT)}/v1",
        "auth": {"type": "bearer", "key_ref": KEY_ENV},
        "models": models,
        "quirks": {"stream_usage": True, "json_mode": "native"},
        "notes": "由引擎侧载自动生成：目录来自宿主的 /v1/models，不要手改，重启即被覆盖。"
                 "workbuddy/*（国际版）实测 400，已排除；buddy/*（国内版）保留。",
    }
    target = HOME_DIR / "providers" / f"{PROVIDER_ID}.json"
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(spec, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(target)
    return len(models)


def start() -> dict:
    """拉起或复用内置 JetHub。失败不阻塞引擎启动 —— 只是少一家厂商。"""
    global _process, _started
    if _started:
        return {"ok": True, "reused": True, "models": 0, "note": "已启动"}

    target = host.launch_target()
    key = host.read_key()

    reused = bool(key) and _serving(GW_PORT, key)
    if not reused:
        if target is None:
            return {
                "ok": False,
                "message": f"在 {host.root()} 下找不到可用的 JetHub 宿主"
                           "（build/main.cjs + node、jethub-gw.exe、jethub.exe 都没有）",
            }
        label, command = target
        try:
            _process = host.spawn(command, label, RPC_PORT, GW_PORT)
        except OSError as exc:
            return {"ok": False, "message": f"拉起 JetHub 失败（{label}）：{exc}"}

    key_ref: list[str] = [key]
    if not _wait_ready(None if reused else _process, key_ref):
        if _process is not None:
            stop()
        return {"ok": False, "message": "JetHub 网关 40 秒内未就绪，详见 logs/jethub.log"}

    key = key_ref[0]
    os.environ[KEY_ENV] = key

    # 同时落到 secrets.json：里面可能躺着旧版宿主留下的死密钥（实测有过，
    # 43 位、与当前网关不符）。只盖住进程内存的话，一旦 SNEVOL_JETHUB=0，
    # 下一次启动就会拿那把旧钥匙去撞 401，且界面上看不出原因。
    from . import registry as registry_mod

    try:
        registry_mod.registry.save_key(PROVIDER_ID, key)
    except (KeyError, OSError):
        pass

    try:
        count = _sync_catalog(key)
    except (urllib.error.URLError, OSError, ValueError) as exc:
        count = 0
        note = f"目录同步失败：{exc}"
    else:
        note = ""

    # 厂商文件变了，注册表要重读，否则 candidates() 看不到这些模型。
    registry_mod.registry.reload()

    _started = True
    result = {
        "ok": True,
        "reused": reused,
        "models": count,
        "base_url": f"{_base(GW_PORT)}/v1",
        "host": str(host.root()),
        "launch": "复用已就绪实例" if reused else target[0],
    }
    if note:
        result["note"] = note
    return result


def stop() -> None:
    """只回收自己拉起的实例；用户手开的那份不动。"""
    global _process, _started
    proc, _process = _process, None
    _started = False
    if proc is not None:
        host.kill_tree(proc)


def active() -> bool:
    return _started
