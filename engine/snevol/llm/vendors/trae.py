"""TRAE（字节）直连适配器 —— SOLO 协议，不是 OpenAI 形状。

依据：宿主 bundle 里的 `lib/trae.js`（`transformToSOLOBody` / `traeSOLOHeaders` /
`consumeSse` 的注释）。关键差异：

- 端点：`POST {agentHost}/api/agent/v3/llm_utils_chat`，agentHost 是
  `https://trae-api-cn.mchost.guru`（**不是** `api.trae.cn`，那只是账号中心）
- 鉴权：`Authorization: Cloud-IDE-JWT <token>`，外加 `X-Cloudide-Token` /
  `X-Ide-Token` 三个头都要带同一个 token
- 设备身份：`X-Uid`、`X-Device-Id`、`X-Machine-Id` 必须与登录时一致，
  否则会被判换机（`machine_id` 代次默认 0 = 原样，不做轮换）
- 请求体：`function`（渠道）、`config_name`（模型），消息 content 要包成 `[{type:text,text}]`
- 响应：**自定义 SSE**，事件名有意义：
  `event:output` → response/reasoning_content；`event:token_usage`；`event:done`；`event:error`

模型目录：上游没有稳定的公开目录接口，用 bundle 里的 fallback 列表（22 个，200k 上下文）。
"""

from __future__ import annotations

from collections.abc import AsyncIterator
from typing import Any

from .base import VendorAdapter, VendorError, classify, client, sse_events  # noqa: F401  (sse_events 仅供参考)

AGENT_HOST = "https://trae-api-cn.mchost.guru"
CHAT_PATH = "/api/agent/v3/llm_utils_chat"
FUNCTION = "solo_work_lite"
USER_AGENT = "Trae/0.1.52"
APP_ID = "6eefa01c-1036-4c7e-9ca5-d891f63bfcd8"
IDE_VERSION = "0.1.52"
IDE_VERSION_CODE = "20260811"
OS_VERSION = "macOS 15.7.4"
DEVICE_BRAND = "Apple"

# 上游目录接口不稳定，用宿主里实测过的清单兜底（上下文统一 200k）
FALLBACK_MODELS: tuple[tuple[str, str], ...] = (
    ("DeepSeek-V4-Flash-Official", "DeepSeek V4 Flash Official"),
    ("DeepSeek-V4-Pro", "DeepSeek V4 Pro"),
    ("DeepSeek-V4-Flash", "DeepSeek V4 Flash"),
    ("Doubao-Seed-2.1-Pro", "Doubao Seed 2.1 Pro"),
    ("Doubao-Seed-2.1-Turbo", "Doubao Seed 2.1 Turbo"),
    ("Doubao-Seed-2.0-Code", "Doubao Seed 2.0 Code"),
    ("seed-code-pro-0430", "Seed Code Pro 0430"),
    ("glm-5.2", "GLM-5.2"),
    ("glm-5-turbo", "GLM-5 Turbo"),
    ("glm-5", "GLM-5"),
    ("kimi-k3", "Kimi K3"),
    ("kimi-k2.7-code", "Kimi K2.7 Code"),
    ("kimi-k2.6", "Kimi K2.6"),
    ("minimax-m3", "MiniMax M3"),
    ("qwen-3.7-plus", "Qwen 3.7 Plus"),
    ("sagitta", "Sagitta"),
    ("aquila", "Aquila"),
)


def solo_headers(cred) -> dict[str, str]:
    token = str(cred.get("access_token") or "")
    headers = {
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
        "User-Agent": USER_AGENT,
        "Authorization": f"Cloud-IDE-JWT {token}",
        "X-Cloudide-Token": token,
        "X-Ide-Token": token,
        "X-Uid": str(cred.get("uid") or ""),
        "X-App-Id": APP_ID,
        "X-App-Version": "default",
        "X-Ide-Version": IDE_VERSION,
        "X-Ide-Version-Code": IDE_VERSION_CODE,
        "X-App-Version-Code": IDE_VERSION_CODE,
        "X-Ide-Version-Type": "stable",
        "X-Device-Type": "macos",
        "X-OS-Version": OS_VERSION,
        "X-Device-Brand": DEVICE_BRAND,
        "Request-Traffic-Type": "prod",
    }
    if cred.get("machine_id"):
        headers["X-Machine-Id"] = str(cred.get("machine_id"))
    if cred.get("device_id"):
        headers["X-Device-Id"] = str(cred.get("device_id"))
    return headers


def solo_body(model: str, messages: list[dict[str, Any]], **opts: Any) -> dict[str, Any]:
    """OpenAI 形状 → SOLO 形状（纯函数，可单测）。"""
    config = model.split("__")[0] if "__" in model else model
    body: dict[str, Any] = {
        "model": config,
        "config_name": config,
        "function": FUNCTION,
        "stream": True,
        "messages": [
            {
                **{k: v for k, v in m.items() if k != "content"},
                "content": [{"type": "text", "text": m.get("content") or ""}],
            }
            for m in messages
        ],
    }
    if opts.get("max_tokens") is not None:
        body["max_tokens"] = opts["max_tokens"]
    if opts.get("temperature") is not None:
        body["temperature"] = opts["temperature"]
    if opts.get("stop"):
        body["stop"] = opts["stop"]
    if opts.get("reasoning_effort"):
        body["reasoning_effort"] = opts["reasoning_effort"]
    return body


def parse_solo_event(event: str, data: str) -> dict[str, Any] | None:
    """SOLO 的 SSE 是"有名字的事件"，和 OpenAI 的纯 data 行不同。纯函数，可单测。"""
    import json

    try:
        payload = json.loads(data) if data else {}
    except ValueError:
        return None
    if not isinstance(payload, dict):
        return None
    if event == "output":
        return {
            "type": "chunk",
            "text": payload.get("response") or "",
            "reasoning": payload.get("reasoning_content") or "",
        }
    if event == "token_usage":
        return {
            "type": "usage",
            "input_tokens": int(payload.get("prompt_tokens") or 0),
            "output_tokens": int(payload.get("completion_tokens") or 0),
        }
    if event == "done":
        return {"type": "done", "finish": str(payload.get("finish_reason") or "stop")}
    if event == "error":
        return {"type": "error", "code": payload.get("code"),
                "message": str(payload.get("message") or "上游错误")}
    return None


async def iter_solo(resp) -> AsyncIterator[dict[str, Any]]:
    """按 `event:` / `data:` 成对解析 SOLO 流。"""
    event = ""
    async for line in resp.aiter_lines():
        if not line:
            event = ""
            continue
        if line.startswith("event:"):
            event = line[6:].strip()
            continue
        if not line.startswith("data:"):
            continue
        parsed = parse_solo_event(event, line[5:].strip())
        if parsed is None:
            continue
        yield parsed
        if parsed["type"] in ("done", "error"):
            return


class TraeAdapter(VendorAdapter):
    id = "trae"
    label = "TRAE（字节）"

    async def models(self, cred) -> list[dict[str, Any]]:
        # 没有稳定目录接口：直接给兜底清单，避免为了列表去猜端点
        return [
            {
                "id": f"trae/{mid}",
                "api_id": mid,
                "label": name,
                "ctx_in": 200_000,
                "ctx_out": 32_000,
                "caps": ["chat", "long_form", "json", "tools"],
                "price": {"input": 0.0, "output": 0.0, "cached_input": 0.0},
                "quality": {"long_form": 3, "prose": 3, "json": 4, "planning": 3},
            }
            for mid, name in FALLBACK_MODELS
        ]

    async def stream(self, cred, model: str, messages: list[dict[str, Any]],
                     **opts: Any) -> AsyncIterator[dict[str, Any]]:
        api_id = model.split("/", 1)[1] if "/" in model else model
        resp = await client().post(AGENT_HOST + CHAT_PATH,
                                   json=solo_body(api_id, messages, **opts),
                                   headers=solo_headers(cred))
        if resp.status_code >= 400:
            text = (await resp.aread()).decode("utf-8", "replace")[:600]
            raise VendorError(f"trae HTTP {resp.status_code}: {text[:200]}",
                              kind=classify(resp.status_code, text),
                              status=resp.status_code, vendor=self.id)

        finish = "stop"
        async for ev in iter_solo(resp):
            if ev["type"] == "chunk":
                if ev.get("reasoning"):
                    yield {"type": "reasoning", "text": ev["reasoning"]}
                if ev.get("text"):
                    yield {"type": "delta", "text": ev["text"]}
            elif ev["type"] == "usage":
                yield {"type": "usage", "input_tokens": ev["input_tokens"],
                       "output_tokens": ev["output_tokens"], "cached_tokens": 0}
            elif ev["type"] == "done":
                finish = ev["finish"]
            elif ev["type"] == "error":
                raise VendorError(f"trae: {ev['message']}",
                                  kind=classify(400, str(ev["message"])), vendor=self.id)
        yield {"type": "done", "finish": finish}
