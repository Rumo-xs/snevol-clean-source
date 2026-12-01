"""音色目录、配音表、段落清单的读写。

文件位置与字段与 Dart 侧完全一致：切引擎不该让用户重配一遍。
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from ..paths import HOME_DIR, PROJECTS_DIR

BUILTIN_VOICES: list[dict[str, Any]] = [
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "alex", "label": "沉稳男声", "gender": "male", "tags": ["叙述", "中年"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "benjamin", "label": "低沉男声", "gender": "male", "tags": ["反派", "压迫感"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "charles", "label": "清朗男声", "gender": "male", "tags": ["少年", "干净"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "david", "label": "温润男声", "gender": "male", "tags": ["书生", "柔和"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "anna", "label": "柔和女声", "gender": "female", "tags": ["叙述", "温柔"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "bella", "label": "明亮女声", "gender": "female", "tags": ["少女", "活泼"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "claire", "label": "清冷女声", "gender": "female", "tags": ["高冷", "克制"]},
    {"provider": "siliconflow", "model": "FunAudioLLM/CosyVoice2-0.5B",
     "voice": "diana", "label": "成熟女声", "gender": "female", "tags": ["御姐", "稳重"]},
    {"provider": "openai", "model": "tts-1", "voice": "alloy",
     "label": "中性·均衡", "gender": "neutral", "tags": ["通用"]},
    {"provider": "openai", "model": "tts-1", "voice": "echo",
     "label": "中性·沉稳", "gender": "male", "tags": ["叙述"]},
    {"provider": "openai", "model": "tts-1", "voice": "nova",
     "label": "中性·明亮", "gender": "female", "tags": ["年轻"]},
    {"provider": "openai", "model": "tts-1", "voice": "onyx",
     "label": "中性·厚重", "gender": "male", "tags": ["旁白"]},
    {"provider": "openai", "model": "tts-1", "voice": "shimmer",
     "label": "中性·轻盈", "gender": "female", "tags": ["温柔"]},
]


def ensure_dir_safe(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)


def audio_root(pid: str) -> Path:
    return PROJECTS_DIR / pid / "audio"


def chapter_dir(pid: str, cid: str) -> Path:
    return audio_root(pid) / cid


def cast_path(pid: str) -> Path:
    return audio_root(pid) / "cast.json"


def manifest_path(pid: str, cid: str) -> Path:
    return chapter_dir(pid, cid) / "manifest.json"


def progress_path(pid: str, cid: str) -> Path:
    return chapter_dir(pid, cid) / "progress.json"


def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return default


def _write_json(path: Path, data: Any) -> None:
    """同目录临时名 → 原子替换。写到一半断电不能留下半截 json。"""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(path)


def custom_voices() -> list[dict[str, Any]]:
    data = _read_json(HOME_DIR / "tts" / "voices.json", [])
    if not isinstance(data, list):
        return []
    out = []
    for item in data:
        if isinstance(item, dict) and str(item.get("voice") or "").strip():
            item = {**item, "builtin": False}
            out.append(item)
    return out


def all_voices() -> list[dict[str, Any]]:
    seen: set[str] = set()
    out = []
    for v in [*BUILTIN_VOICES, *custom_voices()]:
        key = f"{v.get('provider')}|{v.get('model')}|{v.get('voice')}"
        if key in seen:
            continue
        seen.add(key)
        out.append(v)
    return out


def voices_for(provider: str, model: str) -> list[dict[str, Any]]:
    hit = [
        v for v in all_voices()
        if (not provider or v.get("provider") == provider)
        and (not model or not v.get("model") or v.get("model") == model)
    ]
    if hit:
        return hit
    return [{"provider": provider, "model": model, "voice": "", "label": "自定义 voice",
             "gender": "neutral", "builtin": False}]


def default_cast() -> dict[str, Any]:
    return {
        "version": 1,
        "provider": "",
        "model": "",
        "narrator": {"voice": "", "speed": 1.0, "note": ""},
        "unknown": {"voice": "", "speed": 1.0, "note": ""},
        "characters": {},
    }


def load_cast(pid: str) -> dict[str, Any]:
    data = _read_json(cast_path(pid), None)
    if not isinstance(data, dict):
        return default_cast()
    base = default_cast()
    base.update({
        "version": data.get("version", 1),
        "provider": str(data.get("provider") or ""),
        "model": str(data.get("model") or ""),
        "narrator": {**base["narrator"], **((data.get("narrator") or {}) if isinstance(data.get("narrator"), dict) else {})},
        "unknown": {**base["unknown"], **((data.get("unknown") or {}) if isinstance(data.get("unknown"), dict) else {})},
        "characters": {
            str(k): {"voice": str((v or {}).get("voice") or ""),
                     "speed": float((v or {}).get("speed") or 1.0),
                     "note": str((v or {}).get("note") or "")}
            for k, v in (data.get("characters") or {}).items() if isinstance(v, dict)
        },
    })
    return base


def save_cast(pid: str, cast: dict[str, Any]) -> None:
    _write_json(cast_path(pid), cast)


def load_manifest(pid: str, cid: str) -> dict[str, Any] | None:
    data = _read_json(manifest_path(pid, cid), None)
    return data if isinstance(data, dict) else None


def save_manifest(pid: str, cid: str, manifest: dict[str, Any]) -> None:
    import time
    manifest["updated"] = int(time.time() * 1000)
    _write_json(manifest_path(pid, cid), manifest)


def read_progress(pid: str, cid: str) -> dict[str, Any]:
    data = _read_json(progress_path(pid, cid), None)
    return data if isinstance(data, dict) else {"running": False, "phase": "idle"}


def write_progress(pid: str, cid: str, progress: dict[str, Any]) -> None:
    import time
    progress["updated"] = int(time.time() * 1000)
    _write_json(progress_path(pid, cid), progress)
