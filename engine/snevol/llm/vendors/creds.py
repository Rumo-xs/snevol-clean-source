"""从 JetHub 的凭据库里取"登录后拿到的凭据"。

定位：这个模块**只读凭据，不碰 JetHub 的网关**。JetHub 退化成登录工具
（浏览器扫码 → 写凭据），真正发请求由本包的 vendor 适配器直连厂商。

凭据文件：`<宿主根>/data/config/key/credentials.yaml`（YAML，dsh-credentials-local
的格式：`version: 1` + `refs: {REF: "<json 字符串或纯字符串>"}` + `records:`）。
用 PyYAML 解析，不手撕缩进 —— 值里有跨行的引号标量，行级处理会切坏。
"""

from __future__ import annotations

import json
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import yaml

from ..jethub_host import key_file, root as host_root


@dataclass
class Credential:
    """一条账号凭据。`payload` 是 ref 值解析后的 JSON（解析不了就是纯字符串）。"""

    ref: str
    raw: str
    payload: dict[str, Any]
    mtime: float

    def get(self, key: str, default: Any = None) -> Any:
        return self.payload.get(key, default)


_lock = threading.Lock()
_cache: dict[str, Any] = {"path": "", "mtime": 0.0, "refs": {}}


def credentials_path() -> Path:
    """凭据文件路径：优先环境变量，否则宿主根下的 data/config/key。"""
    import os

    env = os.environ.get("JETHUB_CREDENTIALS_FILE", "").strip()
    if env:
        return Path(env).expanduser()
    return host_root() / "data" / "config" / "key" / "credentials.yaml"


def gateway_key() -> str:
    """JetHub 网关密钥（用于读它的 /v1/models 做对账，不是发 chat 用）。"""
    try:
        return key_file().read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def _load_refs(path: Path) -> dict[str, str]:
    try:
        doc = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    except (OSError, yaml.YAMLError):
        return {}
    refs = doc.get("refs") if isinstance(doc, dict) else None
    if not isinstance(refs, dict):
        return {}
    return {str(k): str(v) for k, v in refs.items() if isinstance(v, (str, int, float))}


def _refs() -> dict[str, str]:
    """带 mtime 失效的重读：登录后文件会变，缓存不能一直旧。"""
    path = credentials_path()
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return {}
    with _lock:
        if _cache["path"] == str(path) and _cache["mtime"] == mtime:
            return dict(_cache["refs"])
        refs = _load_refs(path)
        _cache.update(path=str(path), mtime=mtime, refs=refs)
        return dict(refs)


def credential(ref: str) -> Credential | None:
    raw = _refs().get(ref)
    if raw is None:
        return None
    payload: dict[str, Any]
    try:
        parsed = json.loads(raw)
        payload = parsed if isinstance(parsed, dict) else {"value": parsed}
    except (ValueError, TypeError):
        payload = {"value": raw}
    try:
        mtime = credentials_path().stat().st_mtime
    except OSError:
        mtime = 0.0
    return Credential(ref=ref, raw=raw, payload=payload, mtime=mtime)


# ref 前缀 → 适配器 id。注册新厂商时只改这张表 + 新增一个 adapter。
REF_PREFIX: tuple[tuple[str, str], ...] = (
    ("BUDDY_ACCOUNT_", "codebuddy"),
    ("WORKBUDDY_ACCOUNT_", "codebuddy"),
    ("QODERCN_ACCOUNT_", "qoder"),
    ("QODER_ACCOUNT_", "qoder"),
    ("TRAE_ACCOUNT_", "trae"),
    ("CODEARTS_ACCOUNT_", "codearts"),
    ("OPENCODE_ACCOUNT_", "opencode"),
    ("OPENCODE_ANON_", "opencode"),
)


def accounts(vendor: str) -> list[Credential]:
    """某个适配器下的全部账号凭据（按 ref 名排序，顺序稳定）。"""
    out: list[Credential] = []
    for ref in sorted(_refs()):
        for prefix, vid in REF_PREFIX:
            if ref.startswith(prefix) and vid == vendor:
                cred = credential(ref)
                if cred is not None:
                    out.append(cred)
                break
    return out


def first_usable(vendor: str) -> Credential | None:
    """挑一个没过期的账号。过期判定按各家自己的字段来，这里只做粗筛。"""
    now_ms = time.time() * 1000
    for cred in accounts(vendor):
        exp = cred.get("expires_at") or cred.get("expire_time")
        try:
            if exp and float(exp) <= now_ms:
                continue
        except (TypeError, ValueError):
            pass
        return cred
    return None


def summary() -> dict[str, Any]:
    """给状态页用：每个厂商各有几个账号、文件在哪（不吐任何凭据值）。"""
    refs = _refs()
    counts: dict[str, int] = {}
    for ref in refs:
        for prefix, vid in REF_PREFIX:
            if ref.startswith(prefix):
                counts[vid] = counts.get(vid, 0) + 1
                break
    return {
        "path": str(credentials_path()),
        "exists": credentials_path().exists(),
        "refs": len(refs),
        "vendors": counts,
    }
