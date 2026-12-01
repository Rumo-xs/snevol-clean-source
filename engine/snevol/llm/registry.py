"""声明式厂商注册表：加载 providers/*.json，解析密钥，提供能力查询。

两层覆盖：内置（engine/providers）→ 用户（$SNEVOL_HOME/providers）。
用户层保存的是完整副本，改内置厂商不会污染仓库文件。
"""

from __future__ import annotations

import json
import os
import threading
import time
from pathlib import Path
from typing import Any

from pydantic import BaseModel, Field, ValidationError

from ..paths import HOME_DIR, KEY_DIR, SECRETS_PATH, ensure_dirs, user_provider_dirs
from .. import textio


class Price(BaseModel):
    input: float = 0.0        # 每 1M token 美元价
    output: float = 0.0
    cached_input: float = 0.0


class ModelSpec(BaseModel):
    id: str
    # 发给上游的模型名。留空则用 id。
    # 网关（one-api / new-api / jethub 等）常要求 provider/model 形式，
    # 或者同一模型在不同网关叫法不同 —— 用这个字段解耦，不必污染本地标识。
    api_id: str = ""
    label: str = ""
    ctx_in: int = 32768
    ctx_out: int = 4096
    caps: list[str] = Field(default_factory=list)
    price: Price = Field(default_factory=Price)
    # 0-5 的主观能力分，路由用；键为 planning / prose / json / long_form
    quality: dict[str, int] = Field(default_factory=dict)
    deprecated: bool = False

    @property
    def api_model(self) -> str:
        return (self.api_id or self.id).strip()

    def score(self, caps: list[str]) -> float:
        """能力命中后的性价比分：质量分之和 / 单 token 成本。"""
        if not caps:
            return 1.0
        q = sum(self.quality.get(c, 3) for c in caps)
        # 分母设下限：免费模型（0 价）不能因为除以极小值而压过一切，
        # 否则没在运行的本地 Ollama 会永远排在候选首位，每次请求先白撞两次。
        unit = max(self.price.input + self.price.output, 0.5)
        return (q + 1) / unit


class AuthSpec(BaseModel):
    type: str = "bearer"                # bearer / header / query / none
    header: str = "authorization"
    prefix: str = "Bearer "
    key_ref: str = ""                   # 环境变量名或 secrets.json 的键
    query_param: str = ""


class ProviderSpec(BaseModel):
    id: str
    label: str = ""
    protocol: str = "openai"            # openai / anthropic / gemini / custom
    base_url: str = ""
    auth: AuthSpec = Field(default_factory=AuthSpec)
    models: list[ModelSpec] = Field(default_factory=list)
    quirks: dict[str, Any] = Field(default_factory=dict)
    enabled: bool = True
    notes: str = ""

    def model(self, model_id: str) -> ModelSpec | None:
        return next((m for m in self.models if m.id == model_id), None)


def user_providers_dir():
    return HOME_DIR / "providers"


def _migrate_legacy_secrets() -> None:
    """把旧的单文件 secrets.json 拆成 `data/config/key/<REF>.json`。

    只搬一次：搬完把旧文件改名成 `secrets.json.migrated`，避免两份并存时
    读到的还是旧值（实测过旧密钥覆盖新密钥导致的 401，且界面看不出来）。
    新目录里已经有同名 ref 时不覆盖 —— 以新文件为准。
    """
    if not SECRETS_PATH.exists():
        return
    try:
        raw = json.loads(SECRETS_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return
    entries = raw.get("providers", raw)
    if not isinstance(entries, dict):
        return
    ensure_dirs()
    for ref, value in entries.items():
        if not isinstance(value, str) or not value:
            continue
        target = KEY_DIR / f"{ref}.json"
        if target.exists():
            continue
        _write_key_file(ref, value)
    try:
        SECRETS_PATH.replace(SECRETS_PATH.with_suffix(".json.migrated"))
    except OSError:
        pass


def _write_key_file(ref: str, key: str) -> Path:
    ensure_dirs()
    target = KEY_DIR / f"{ref}.json"
    payload = {"ref": ref, "key": key, "updated_at": time.strftime("%Y-%m-%dT%H:%M:%S")}
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(target)
    return target


def _read_secrets() -> dict[str, str]:
    """读 `data/config/key/*.json`。一个 ref 一个文件，文件名即 ref。"""
    _migrate_legacy_secrets()
    out: dict[str, str] = {}
    if not KEY_DIR.exists():
        return out
    for path in sorted(KEY_DIR.glob("*.json")):
        try:
            doc = textio.read_json(path)
        except (OSError, json.JSONDecodeError):
            continue
        if not isinstance(doc, dict):
            continue
        value = doc.get("key")
        if isinstance(value, str) and value:
            out[str(doc.get("ref") or path.stem)] = value
    return out


def _jethub_ready() -> bool:
    """内置 JetHub 是否已经能收请求。

    它的目录是从上一次运行落盘的，所以引擎刚起、宿主还在绑端口的那十来秒里，
    模型是「有」的、分数还是最高的（零价），一被选中就是 401。
    侧载没就绪就先别选它 —— 宁可回落云厂商。
    用户自己用 SNEVOL_JETHUB=0 关掉侧载，或自己配了别的 jethub 厂商时，不做拦截。
    """
    if os.environ.get("SNEVOL_JETHUB") == "0":
        return True
    try:
        from .jethub_sidecar import active
    except ImportError:
        return True
    return active()


def _vendor_has_account(spec) -> bool:
    """直连厂商必须有"没过期的账号凭据"才进候选。

    凭据来自 JetHub 登录落盘的文件；清空账号或凭据过期时，模型声明还在，
    但发出去就是 401 —— 和 jethub 冷启动那个坑同一类，一律先挡在候选外。
    """
    try:
        from .vendors import creds as vendor_creds
    except ImportError:
        return True
    vendor = str(spec.quirks.get("vendor") or spec.id)
    return vendor_creds.first_usable(vendor) is not None


class Registry:
    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._providers: dict[str, ProviderSpec] = {}
        self._sources: dict[str, str] = {}   # id -> builtin | custom | overridden
        self._errors: list[str] = []
        self.reload()

    def reload(self) -> None:
        with self._lock:
            providers: dict[str, ProviderSpec] = {}
            sources: dict[str, str] = {}
            errors: list[str] = []
            udir = user_providers_dir()

            # 先内置后用户，后加载的覆盖前面的
            for directory in reversed(user_provider_dirs()):
                if not directory.exists():
                    continue
                is_user = directory.resolve() == udir.resolve()
                for path in sorted(directory.glob("*.json")):
                    try:
                        data = textio.read_json(path)
                        spec = ProviderSpec.model_validate(data)
                    except (OSError, json.JSONDecodeError, ValidationError) as exc:
                        errors.append(f"{path.name}: {exc}")
                        continue
                    if spec.id in providers:
                        sources[spec.id] = "overridden" if is_user else sources[spec.id]
                    else:
                        sources[spec.id] = "custom" if is_user else "builtin"
                    providers[spec.id] = spec

            self._providers = providers
            self._sources = sources
            self._errors = errors

    # ---- 查询 ----

    @property
    def errors(self) -> list[str]:
        return list(self._errors)

    def all(self) -> list[ProviderSpec]:
        return sorted(self._providers.values(), key=lambda p: p.label or p.id)

    def get(self, provider_id: str) -> ProviderSpec | None:
        return self._providers.get(provider_id)

    def source(self, provider_id: str) -> str:
        return self._sources.get(provider_id, "builtin")

    def resolve_key(self, provider_id: str) -> str:
        spec = self._providers.get(provider_id)
        if spec is None:
            return ""
        ref = spec.auth.key_ref or provider_id.upper() + "_API_KEY"
        return os.environ.get(ref, "") or _read_secrets().get(ref, "")

    def has_key(self, provider_id: str) -> bool:
        spec = self._providers.get(provider_id)
        # 本地部署（Ollama / LM Studio）不需要密钥，不能因缺 key 被排除
        if spec is not None and spec.auth.type == "none":
            return True
        return bool(self.resolve_key(provider_id))

    def candidates(self, caps: list[str], tokens_hint: int = 0) -> list[tuple[ProviderSpec, ModelSpec]]:
        """按能力过滤并按性价比降序返回，供 router 取用。"""
        out: list[tuple[ProviderSpec, ModelSpec]] = []
        for spec in self._providers.values():
            if not spec.enabled or not self.has_key(spec.id):
                continue
            if spec.id == "jethub" and not _jethub_ready():
                continue
            if spec.protocol == "vendor" and not _vendor_has_account(spec):
                continue
            for model in spec.models:
                if model.deprecated:
                    continue
                if caps and not set(caps).issubset(set(model.caps)):
                    continue
                if tokens_hint and model.ctx_in < tokens_hint + 512:
                    continue
                out.append((spec, model))
        # 用户自己加的本地厂商（Ollama / LM Studio）不需要密钥，同分时会压过
        # 云厂商；本机没开服务就会每次白撞超时。降权，让云厂商优先。
        # 注意：我们不再预置任何本地厂商，这是为「用户自己加了但没启动」兜底。
        def rank(pair: tuple[ProviderSpec, ModelSpec]) -> float:
            spec, model = pair
            weight = 0.3 if spec.auth.type == "none" else 1.0
            return model.score(caps) * weight

        out.sort(key=rank, reverse=True)
        return out

    def masked_keys(self) -> dict[str, str]:
        """给前端看的掩码，绝不返回明文。"""
        result: dict[str, str] = {}
        for spec in self._providers.values():
            key = self.resolve_key(spec.id)
            result[spec.id] = f"{key[:4]}…{key[-4:]}" if len(key) > 10 else ("已配置" if key else "")
        return result

    # ---- 写入（只写用户层，不动仓库内文件）----

    def save_provider(self, spec: ProviderSpec) -> None:
        ensure_dirs()
        target = user_providers_dir() / f"{spec.id}.json"
        target.parent.mkdir(parents=True, exist_ok=True)
        data = spec.model_dump(exclude_none=True)
        target.write_text(
            json.dumps(data, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        self.reload()

    def delete_provider(self, provider_id: str) -> bool:
        """只允许删用户层。内置配置删不掉，避免把出厂设置弄没。"""
        target = user_providers_dir() / f"{provider_id}.json"
        if not target.exists():
            return False
        target.unlink()
        self.reload()
        return True

    def save_key(self, provider_id: str, key: str) -> None:
        """写单个密钥到 `data/config/key/<REF>.json`，不再维护汇总文件。"""
        spec = self._providers.get(provider_id)
        if spec is None:
            raise KeyError(provider_id)
        ref = spec.auth.key_ref or provider_id.upper() + "_API_KEY"

        _migrate_legacy_secrets()
        target = KEY_DIR / f"{ref}.json"
        if key:
            _write_key_file(ref, key)
        elif target.exists():
            target.unlink()
        self.reload()


registry = Registry()
