"""CodeBuddy / WorkBuddy 直连适配器（原厂上游，不经 JetHub 网关）。

协议依据：`vendor/dsh-workbuddy-connect/src/upstream.ts`（MIT，已在本仓库留档）。
那份代码在真上游上跑过，这里做的是把它 Python 化，并去掉"中间网关"这层：

- 端点：`POST {base}/v2/chat/completions`，`base` 由凭据里的 domain 决定
  （`*.workbuddy.ai` → www.workbuddy.ai，其余 → copilot.tencent.com）
- **必须** `stream:true`：上游不接受非流式，非流式调用由上层把流收完再返回
- 角色：上游只认 `system`，`developer` 会被判 `11128 unapproved channel`
- 思考档位走扁平 `reasoning_effort`；嵌套 `reasoning` 对象会让它反而不思考
- 模型目录：`GET {base}/console/enterprises/personal/models`，只取 `agents[].name=='cli'` 那批
"""

from __future__ import annotations

from collections.abc import AsyncIterator
from typing import Any

from .base import VendorAdapter, VendorError, classify, client, sse_events

CN_BASE = "https://copilot.tencent.com"
GLOBAL_BASE = "https://www.workbuddy.ai"
BILLING_CN = "https://www.codebuddy.cn"
CHAT_PATH = "/v2/chat/completions"
MODELS_PATH = "/console/enterprises/personal/models"
UA = "CLI/2.63.2 CodeBuddy/2.63.2"

MULTIMODAL = ("glm-5v-turbo", "kimi-k2.7", "kimi-k2.6", "minimax-m3")


def base_for(domain: str) -> str:
    d = (domain or "").strip().lower()
    return GLOBAL_BASE if d.endswith("workbuddy.ai") else CN_BASE


def referer_for(domain: str) -> str:
    d = (domain or "").strip().lower()
    return GLOBAL_BASE if d.endswith("workbuddy.ai") else BILLING_CN


def common_headers(domain: str) -> dict[str, str]:
    referer = referer_for(domain)
    return {
        "Accept": "application/json, text/plain, */*",
        "X-Requested-With": "XMLHttpRequest",
        "Origin": referer,
        "Referer": f"{referer}/",
        "User-Agent": UA,
    }


def chat_headers(cred, domain: str) -> dict[str, str]:
    uid = str(cred.get("user_id") or "")
    ent = str(cred.get("enterprise_id") or "")
    headers = {
        **common_headers(domain),
        "Content-Type": "application/json",
        "Authorization": f"Bearer {cred.get('access_token') or ''}",
        "X-Product": "SaaS",
    }
    # 这三个头是官方 CLI 的约定：缺值时要显式声明"没有"，而不是留空
    headers["X-User-Id" if uid else "X-No-User-Id"] = uid or "1"
    headers["X-Enterprise-Id" if ent else "X-No-Enterprise-Id"] = ent or "1"
    headers["X-Domain" if domain else "X-No-Department-Info"] = domain or "1"
    return headers


def _flatten_tool_choice(body: dict[str, Any]) -> None:
    choice = body.get("tool_choice")
    if choice is None:
        return
    if isinstance(choice, str):
        if choice.strip().lower() == "none":
            body.pop("tool_choice", None)
            body.pop("tools", None)
            body.pop("functions", None)
        return
    if isinstance(choice, dict):
        kind = str(choice.get("type") or "").strip().lower()
        if kind == "none":
            body.pop("tool_choice", None)
            body.pop("tools", None)
            body.pop("functions", None)
        elif kind in ("auto", "required"):
            body["tool_choice"] = kind
        elif kind == "function":
            fn = choice.get("function") if isinstance(choice.get("function"), dict) else {}
            name = str(fn.get("name") or choice.get("name") or "").strip()
            body["tool_choice"] = name or "auto"
        else:
            body.pop("tool_choice", None)
        return
    body.pop("tool_choice", None)


def prepare_body(payload: dict[str, Any]) -> dict[str, Any]:
    """把 OpenAI 形状的请求体收敛成上游认的样子（纯函数，可单测）。"""
    body = dict(payload)
    body["stream"] = True                      # 上游拒绝非流式
    body.pop("reasoning", None)                # 嵌套对象会让它不思考
    messages = body.get("messages")
    if isinstance(messages, list):
        fixed = []
        for m in messages:
            if isinstance(m, dict) and m.get("role") == "developer":
                m = {**m, "role": "system"}
            fixed.append(m)
        body["messages"] = fixed
    _flatten_tool_choice(body)
    # 上游不认 stream_options（带 include_usage 会 400），用量从最后一个 chunk 里找
    body.pop("stream_options", None)
    return body


class CodeBuddyAdapter(VendorAdapter):
    """`channel` 用来区分 buddy（国内）与 workbuddy（国际）；协议完全一样。"""

    id = "codebuddy"

    def __init__(self, channel: str = "buddy") -> None:
        self.channel = channel
        self.label = "CodeBuddy（腾讯）" if channel == "buddy" else "WorkBuddy（国际版）"

    async def models(self, cred) -> list[dict[str, Any]]:
        domain = str(cred.get("domain") or "")
        url = base_for(domain) + MODELS_PATH
        resp = await client().get(url, headers={
            "Authorization": f"Bearer {cred.get('access_token') or ''}",
            "Accept": "application/json",
            "Origin": referer_for(domain),
            "Referer": f"{referer_for(domain)}/",
            "User-Agent": UA,
        })
        body = resp.text[:4096]
        if resp.status_code >= 400:
            raise VendorError(f"codebuddy models HTTP {resp.status_code}: {body[:200]}",
                              kind=classify(resp.status_code, body), status=resp.status_code,
                              vendor=self.id)
        try:
            doc = resp.json()
        except ValueError as exc:
            raise VendorError("codebuddy models 返回非 JSON", kind="protocol") from exc
        if not isinstance(doc, dict) or doc.get("code") not in (0, None):
            raise VendorError(f"codebuddy models 业务错误：{doc.get('msg')}", kind="client")
        data = doc.get("data") or {}
        raw = data.get("models") or []
        cli_ids: list[str] = []
        for agent in data.get("agents") or []:
            if isinstance(agent, dict) and agent.get("name") == "cli":
                cli_ids = [str(x) for x in (agent.get("models") or [])]
                break
        by_id = {}
        for item in raw:
            if not isinstance(item, dict) or item.get("disabled") is True:
                continue
            mid = str(item.get("id") or "")
            if not mid:
                continue
            by_id[mid] = item
        out: list[dict[str, Any]] = []
        for mid in cli_ids or list(by_id):
            item = by_id.get(mid)
            if item is None:
                continue
            reasoning = item.get("reasoning") if isinstance(item.get("reasoning"), dict) else {}
            out.append({
                "id": f"{self.channel}/{mid}",
                "api_id": mid,
                "label": str(item.get("name") or mid),
                "ctx_in": int(item.get("maxInputTokens") or 0) or 131072,
                "ctx_out": int(item.get("maxOutputTokens") or 0) or 32768,
                "caps": ["chat", "long_form", "json", "tools"]
                        + (["reasoning"] if reasoning or mid.startswith("hy") else []),
                "price": {"input": 0.0, "output": 0.0, "cached_input": 0.0},
                "quality": {"long_form": 4, "prose": 4, "json": 4, "planning": 4},
            })
        if not out:
            raise VendorError("codebuddy 目录为空（没有 cli 渠道模型）", kind="client")
        return out

    async def stream(self, cred, model: str, messages: list[dict[str, Any]],
                     **opts: Any) -> AsyncIterator[dict[str, Any]]:
        domain = str(cred.get("domain") or "")
        api_id = model.split("/", 1)[1] if "/" in model else model
        payload: dict[str, Any] = {
            "model": api_id,
            "messages": messages,
            "stream": True,
        }
        if opts.get("max_tokens"):
            payload["max_tokens"] = int(opts["max_tokens"])
        if opts.get("temperature") is not None:
            payload["temperature"] = opts["temperature"]
        if opts.get("stop"):
            payload["stop"] = opts["stop"]
        if opts.get("reasoning_effort"):
            payload["reasoning_effort"] = opts["reasoning_effort"]

        resp = await client().post(base_for(domain) + CHAT_PATH,
                                   json=prepare_body(payload),
                                   headers=chat_headers(cred, domain))
        if resp.status_code >= 400:
            text = (await resp.aread()).decode("utf-8", "replace")[:600]
            raise VendorError(
                f"codebuddy {self.channel} HTTP {resp.status_code}: {text[:200]}",
                kind=classify(resp.status_code, text), status=resp.status_code,
                vendor=self.id)

        finish = ""
        async for chunk in sse_events(resp):
            if err := chunk.get("error"):
                msg = err.get("message") if isinstance(err, dict) else str(err)
                raise VendorError(f"codebuddy: {msg}", kind=classify(400, str(msg)),
                                  vendor=self.id)
            usage = chunk.get("usage")
            if isinstance(usage, dict):
                yield {"type": "usage", "input_tokens": int(usage.get("prompt_tokens") or 0),
                       "output_tokens": int(usage.get("completion_tokens") or 0),
                       "cached_tokens": int((usage.get("prompt_tokens_details") or {})
                                            .get("cached_tokens") or 0)}
            for choice in chunk.get("choices") or []:
                delta = choice.get("delta") or {}
                if piece := (delta.get("reasoning_content") or delta.get("reasoning")):
                    yield {"type": "reasoning", "text": piece}
                if piece := delta.get("content"):
                    yield {"type": "delta", "text": piece}
                if fr := choice.get("finish_reason"):
                    finish = fr
        yield {"type": "done", "finish": finish or "stop"}
