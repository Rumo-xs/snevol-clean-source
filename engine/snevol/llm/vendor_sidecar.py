"""厂商直连侧载：把"有登录凭据"的厂商直接暴露成 Snevol 的厂商。

和 jethub 侧载的区别：**这里不拉起任何进程、不经过网关**。
只做两件事：读凭据 → 调该厂商的模型目录接口 → 写用户层厂商声明。
凭据没有的厂商直接跳过（不写文件），所以清理账号后这里自然什么都不出。
"""

from __future__ import annotations

import asyncio
import json
import os

from ..paths import HOME_DIR
from .vendors import VendorError, available as available_vendors, get as get_vendor
from .vendors import creds as vendor_creds


def _label(vendor: str) -> str:
    return {
        "codebuddy": "CodeBuddy（直连）",
        "workbuddy": "WorkBuddy（直连）",
        "opencode": "OpenCode（直连）",
    }.get(vendor, f"{vendor}（直连）")


MARKER = "由厂商直连侧载生成"


def _provider_path(vendor: str):
    return HOME_DIR / "providers" / f"{vendor}.json"


def _is_ours(path) -> bool:
    """这个厂商文件是不是本侧载写的？

    必须判断：用户可能自己配过同名厂商（例如 `opencode` 用的是
    providers/opencode.json 里的静态 key）。我们既不能覆盖它，更不能删它 ——
    一次误删就是「模型突然没了」，且很难联想到侧载。
    """
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    return isinstance(doc, dict) and MARKER in str(doc.get("notes") or "")


def _write_provider(vendor: str, models: list[dict]) -> None:
    spec = {
        "id": vendor,
        "label": _label(vendor),
        "protocol": "vendor",
        # 直连不吃 base_url（端点由适配器按凭据域名决定），留空即可
        "base_url": "",
        "auth": {"type": "none"},
        "models": models,
        "quirks": {"vendor": vendor},
        # 备注只留**一句**：面板上它是单行省略，写长了等于白写。
        # MARKER 是识别标志（is_sidecar 靠它判断），不能动。
        "notes": MARKER + "：直连厂商，重启覆盖。",
    }
    target = _provider_path(vendor)
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(spec, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(target)


def _remove_provider(vendor: str) -> None:
    path = _provider_path(vendor)
    if path.exists() and _is_ours(path):
        path.unlink()


async def _sync_one(vendor: str) -> tuple[str, int, str]:
    existing = _provider_path(vendor)
    if existing.exists() and not _is_ours(existing):
        # 用户自己配了同名厂商（如 opencode 的静态 key）——不接管、不覆盖
        return vendor, 0, "已有同名厂商，跳过（不接管用户配置）"

    cred = vendor_creds.first_usable(vendor)
    if cred is None:
        _remove_provider(vendor)
        return vendor, 0, "没有可用账号"
    adapter = get_vendor(vendor)
    try:
        models = await adapter.models(cred)
    except VendorError as exc:
        _remove_provider(vendor)
        return vendor, 0, f"目录失败：{exc}"
    if not models:
        _remove_provider(vendor)
        return vendor, 0, "目录为空"
    _write_provider(vendor, models)
    return vendor, len(models), ""


async def _sync_all() -> list[dict]:
    results = await asyncio.gather(*[_sync_one(v) for v in available_vendors()])
    out = []
    for vendor, count, note in results:
        item = {"vendor": vendor, "models": count}
        if note:
            item["note"] = note
        out.append(item)
    return out


def start() -> dict:
    """同步所有已登录厂商的目录。失败不阻塞引擎启动。"""
    if os.environ.get("SNEVOL_VENDOR_DIRECT") == "0":
        return {"ok": True, "skipped": True, "note": "SNEVOL_VENDOR_DIRECT=0"}

    info = vendor_creds.summary()
    if not info["refs"]:
        return {"ok": True, "vendors": [], "note": f"没有凭据（{info['path']}）"}

    try:
        vendors = asyncio.run(_sync_all())
    except Exception as exc:  # noqa: BLE001 - 侧载是增强项
        return {"ok": False, "message": f"厂商直连同步失败：{exc}"}

    # 厂商文件变了，注册表要重读
    from . import registry as registry_mod

    registry_mod.registry.reload()
    active = [v for v in vendors if v["models"] > 0]
    return {"ok": True, "vendors": vendors, "ready": len(active)}


def status() -> dict:
    """给设置页看的：哪些厂商有凭据、各自几个账号。"""
    return vendor_creds.summary()
