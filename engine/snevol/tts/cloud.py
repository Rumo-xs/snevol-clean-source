"""云 TTS 请求：OpenAI 兼容的 `POST {base_url}/audio/speech`。

只认这一条协议 —— 硅基流动（CosyVoice）、OpenAI、以及大多数自建网关都是它。
"""

from __future__ import annotations

from typing import Any

import httpx

from ..llm.registry import registry


class TtsError(RuntimeError):
    def __init__(self, message: str, code: str = "upstream", status: int = 0) -> None:
        super().__init__(message)
        self.code = code
        self.status = status


_client: httpx.AsyncClient | None = None


def _shared() -> httpx.AsyncClient:
    global _client
    if _client is None or _client.is_closed:
        _client = httpx.AsyncClient(timeout=httpx.Timeout(90.0, connect=20.0), trust_env=False)
    return _client


async def aclose() -> None:
    global _client
    if _client is not None and not _client.is_closed:
        await _client.aclose()
    _client = None


def default_model(spec: Any) -> str:
    # pydantic v2 把未声明字段收在 model_extra 里；厂商 json 的 tts_default_model 在那里
    extra = getattr(spec, "model_extra", None) or {}
    declared = str(extra.get("tts_default_model") or "").strip()
    if declared:
        return declared
    for m in getattr(spec, "models", []) or []:
        if "tts" in (getattr(m, "caps", []) or []):
            return getattr(m, "id", "")
    models = getattr(spec, "models", []) or []
    return getattr(models[0], "id", "") if models else ""


async def synth(
    *,
    provider_id: str,
    model: str,
    voice: str,
    text: str,
    speed: float = 1.0,
    fmt: str = "mp3",
) -> bytes:
    spec = registry.get(provider_id)
    if spec is None:
        raise TtsError(f"没有这个厂商：{provider_id}", code="no_provider")
    if getattr(spec, "protocol", "openai") != "openai":
        raise TtsError(f"{spec.label or provider_id} 不是 OpenAI 兼容协议，暂不支持语音合成",
                       code="unsupported")
    key = registry.resolve_key(provider_id)
    if not key and getattr(getattr(spec, "auth", None), "type", "bearer") != "none":
        raise TtsError(f"{spec.label or provider_id} 还没配密钥", code="no_key")
    if not text.strip():
        raise TtsError("这一段是空的", code="empty")

    base = (spec.base_url or "").rstrip("/")
    url = f"{base}/audio/speech"
    payload: dict[str, Any] = {
        "model": model or default_model(spec),
        "input": text,
        "voice": voice,
        "response_format": fmt,
    }
    if abs(speed - 1.0) > 0.001:
        payload["speed"] = round(speed, 3)
    headers = {"Authorization": f"Bearer {key}", "Accept": "audio/*"}

    try:
        resp = await _shared().post(url, json=payload, headers=headers)
    except httpx.HTTPError as exc:
        raise TtsError(f"连不上 {spec.label or provider_id}：{exc}", code="timeout") from exc

    if resp.status_code >= 400:
        body = (resp.text or "")[:300]
        code = "no_key" if resp.status_code in (401, 403) else "upstream"
        raise TtsError(f"HTTP {resp.status_code}：{body}", code=code, status=resp.status_code)
    if not resp.content:
        raise TtsError("云服务返回了空音频", code="empty")
    if "json" in (resp.headers.get("content-type") or ""):
        raise TtsError(f"上游返回的不是音频：{(resp.text or '')[:200]}", code="upstream")
    return resp.content
