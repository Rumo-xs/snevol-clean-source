"""厂商与模型的增删改接口。

写入只落在用户层（$SNEVOL_HOME/providers），不修改仓库里的出厂配置。
密钥单独走一张表，写完只回掩码。
"""

from __future__ import annotations

from typing import Any, Callable

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, ValidationError

from ..llm.registry import AuthSpec, ProviderSpec, registry

# 前端下拉用，避免前后端各写一份词表
PROTOCOLS: list[dict[str, str]] = [
    {"id": "openai", "label": "OpenAI 兼容", "hint": "绝大多数厂商：DeepSeek / Kimi / GLM / 通义 / 硅基流动 / Ollama"},
    {"id": "anthropic", "label": "Anthropic Messages", "hint": "Claude 官方"},
    {"id": "gemini", "label": "Google Gemini", "hint": "generateContent"},
    {"id": "custom", "label": "自定义（按 OpenAI 兼容处理）", "hint": "自建网关、one-api、new-api"},
]

CAPS: list[dict[str, str]] = [
    {"id": "chat", "label": "对话", "hint": "基础可用"},
    {"id": "long_form", "label": "长文写作", "hint": "写正文必备，没有它不会被派写字任务"},
    {"id": "json", "label": "结构化输出", "hint": "出计划、剧本、角色卡"},
    {"id": "tools", "label": "工具调用", "hint": "需要函数调用时用"},
    {"id": "planning", "label": "规划推理", "hint": "做总策划与卷纲"},
    {"id": "reasoning", "label": "思维链", "hint": "会额外产出 reasoning 流"},
]

AUTH_TYPES: list[dict[str, str]] = [
    {"id": "bearer", "label": "Authorization: Bearer"},
    {"id": "header", "label": "自定义请求头（如 x-api-key）"},
    {"id": "query", "label": "URL 参数"},
    {"id": "none", "label": "不需要密钥（本地部署）"},
]


class KeyPayload(BaseModel):
    key: str = ""


class DeleteResult(BaseModel):
    ok: bool
    removed: bool = False
    message: str = ""


class RemoteQuery(BaseModel):
    base_url: str
    protocol: str = "openai"
    provider_id: str = ""
    key: str = ""


async def _fetch_models(base_url: str, protocol: str, key: str) -> dict[str, Any]:
    """向上游要模型清单。网关的模型名往往不可猜（provider/model 形式），
    必须能拉一次让人直接选，而不是手抄。"""
    import httpx

    base = base_url.rstrip("/")
    if protocol == "gemini":
        url = f"{base}/models"
        params = {"key": key} if key else {}
        headers: dict[str, str] = {}
    elif protocol == "anthropic":
        url, params = f"{base}/models", {"limit": "1000"}
        headers = {"x-api-key": key, "anthropic-version": "2023-06-01"} if key else {}
    else:
        url, params = f"{base}/models", {}
        # 本地无鉴权网关（Ollama / LM Studio）不需要头发空值
        headers = {"authorization": f"Bearer {key}"} if key else {}

    try:
        async with httpx.AsyncClient(timeout=httpx.Timeout(20.0)) as client:
            resp = await client.get(url, params=params, headers=headers)
            if resp.status_code >= 400:
                return {
                    "ok": False,
                    "code": f"http_{resp.status_code}",
                    "message": resp.text[:400],
                    "models": [],
                }
            data = resp.json()
    except Exception as exc:  # noqa: BLE001 - 上游异常统一转成可展示错误
        return {"ok": False, "code": "network", "message": str(exc)[:400], "models": []}

    items = data.get("data") or data.get("models") or []
    models = []
    for item in items:
        if not isinstance(item, dict):
            continue
        mid = item.get("id") or item.get("name") or ""
        if not mid:
            continue
        if mid.startswith("models/"):
            mid = mid[len("models/"):]
        models.append(
            {
                "id": mid,
                "owned_by": item.get("owned_by") or item.get("publisher") or "",
            }
        )
    models.sort(key=lambda m: m["id"])
    return {"ok": True, "count": len(models), "models": models}


def create_router(auth: Callable[..., Any]) -> APIRouter:
    router = APIRouter(dependencies=[Depends(auth)])

    @router.get("/v1/providers/meta")
    async def meta() -> dict[str, Any]:
        return {
            "protocols": PROTOCOLS,
            "caps": CAPS,
            "auth_types": AUTH_TYPES,
            "user_dir": str(registry_user_dir()),
        }

    @router.put("/v1/providers/{provider_id}")
    async def save_provider(provider_id: str, body: ProviderSpec) -> dict[str, Any]:
        if body.id != provider_id:
            raise HTTPException(status_code=400, detail="路径 id 与 body.id 不一致")
        if not provider_id.strip():
            raise HTTPException(status_code=400, detail="id 不能为空")
        if not body.base_url.strip():
            raise HTTPException(status_code=400, detail="base_url 不能为空")
        for model in body.models:
            if not model.id.strip():
                raise HTTPException(status_code=400, detail="模型 id 不能为空")
        if len({m.id for m in body.models}) != len(body.models):
            raise HTTPException(status_code=400, detail="模型 id 重复")
        try:
            registry.save_provider(body)
        except (OSError, ValidationError) as exc:
            raise HTTPException(status_code=400, detail=f"保存失败：{exc}") from exc
        return {"ok": True, "id": provider_id, "source": registry.source(provider_id)}

    @router.delete("/v1/providers/{provider_id}", response_model=DeleteResult)
    async def delete_provider(provider_id: str) -> DeleteResult:
        spec = registry.get(provider_id)
        if spec is None:
            raise HTTPException(status_code=404, detail="厂商不存在")
        if registry.source(provider_id) == "builtin":
            return DeleteResult(
                ok=False,
                message="这是内置配置，不能删除。可以改成「禁用」，或直接编辑覆盖它。",
            )
        removed = registry.delete_provider(provider_id)
        return DeleteResult(
            ok=removed,
            removed=removed,
            message="已删除自定义配置" if removed else "没有可删除的用户配置",
        )

    @router.put("/v1/providers/{provider_id}/key")
    async def save_key(provider_id: str, body: KeyPayload) -> dict[str, Any]:
        if registry.get(provider_id) is None:
            raise HTTPException(status_code=404, detail="厂商不存在")
        try:
            registry.save_key(provider_id, body.key.strip())
        except OSError as exc:
            raise HTTPException(status_code=500, detail=f"写入密钥失败：{exc}") from exc
        masked = registry.masked_keys().get(provider_id, "")
        return {"ok": True, "has_key": registry.has_key(provider_id), "key_masked": masked}

    @router.post("/v1/providers/{provider_id}/duplicate")
    async def duplicate(provider_id: str, new_id: str) -> dict[str, Any]:
        """复制一份做自定义版本，避免直接改动出厂配置。"""
        spec = registry.get(provider_id)
        if spec is None:
            raise HTTPException(status_code=404, detail="厂商不存在")
        new_id = new_id.strip()
        if not new_id:
            raise HTTPException(status_code=400, detail="新 id 不能为空")
        if registry.get(new_id) is not None:
            raise HTTPException(status_code=409, detail="新 id 已存在")
        clone = spec.model_copy(deep=True)
        clone.id = new_id
        clone.label = f"{spec.label or spec.id}（副本）"
        clone.auth = AuthSpec(type=spec.auth.type, key_ref=new_id.upper() + "_API_KEY")
        registry.save_provider(clone)
        return {"ok": True, "id": new_id}

    @router.get("/v1/providers/{provider_id}/remote-models")
    async def remote_models_saved(provider_id: str) -> dict[str, Any]:
        spec = registry.get(provider_id)
        if spec is None:
            raise HTTPException(status_code=404, detail="厂商不存在")
        return await _fetch_models(
            spec.base_url, spec.protocol, registry.resolve_key(provider_id)
        )

    @router.post("/v1/providers/remote-models")
    async def remote_models_any(q: RemoteQuery) -> dict[str, Any]:
        # 草稿态也能拉：key 直接随请求带过来，不必先保存厂商
        key = q.key.strip() or (
            registry.resolve_key(q.provider_id) if q.provider_id else ""
        )
        return await _fetch_models(q.base_url, q.protocol, key)

    return router


def registry_user_dir():
    from ..llm.registry import user_providers_dir

    return user_providers_dir()
