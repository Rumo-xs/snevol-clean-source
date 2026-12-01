"""有声小说合成服务（Python 引擎侧）。

行为与 Dart 侧 `TtsService` 一一对应：逐段缓存、失败不中断、进度落盘。
两边都读同一份 `audio/` 目录与同一份 cast.json，切引擎不需要重新配。
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import re
import time
from pathlib import Path
from typing import Any

from ..llm.registry import registry
from ..project import store
from . import ffmpeg
from .cloud import TtsError, default_model, synth
from .script import NARRATOR, UNKNOWN, Segment, parse_speech
from .voices import (
    all_voices,
    audio_root,
    chapter_dir,
    ensure_dir_safe,
    load_cast,
    load_manifest,
    read_progress,
    save_cast,
    save_manifest,
    voices_for,
    write_progress,
)

CONCURRENCY = 3
_running: set[str] = set()
_tasks: dict[str, asyncio.Task] = {}


def _hash(text: str) -> str:
    return hashlib.sha1(text.encode("utf-8")).hexdigest()


def _chars(segs: list[Segment]) -> int:
    return sum(s.chars for s in segs)


def _names(project: Any) -> list[str]:
    out: list[str] = []
    for c in getattr(project, "characters", []) or []:
        if (c.name or "").strip():
            out.append(c.name.strip())
        for a in getattr(c, "aliases", []) or []:
            if str(a).strip():
                out.append(str(a).strip())
    return out


def _gender_of(project: Any, name: str) -> str:
    for c in getattr(project, "characters", []) or []:
        if c.name == name or name in (getattr(c, "aliases", []) or []):
            return str(getattr(c, "gender", "") or "")
    return ""


def default_backend() -> tuple[str, str]:
    order = ["siliconflow", "openai"]
    for spec in registry.all():
        if spec.id not in order:
            order.append(spec.id)
    for pid in order:
        spec = registry.get(pid)
        if spec is None or getattr(spec, "protocol", "openai") != "openai":
            continue
        if not registry.has_key(pid):
            continue
        model = default_model(spec)
        if not model:
            for v in all_voices():
                if v.get("provider") == pid:
                    model = str(v.get("model") or "")
                    break
        return pid, model
    return "", ""


def ensure_cast(pid: str) -> dict[str, Any]:
    cast = load_cast(pid)
    if str((cast.get("narrator") or {}).get("voice") or "").strip():
        return cast

    provider, model = default_backend()
    pool = [v for v in voices_for(provider, model) if str(v.get("voice") or "").strip()]
    cast["provider"] = provider
    cast["model"] = model
    cast["narrator"] = {"voice": pool[0]["voice"] if pool else "", "speed": 1.0, "note": ""}
    cast["unknown"] = {
        "voice": pool[1]["voice"] if len(pool) > 1 else (pool[0]["voice"] if pool else ""),
        "speed": 1.0, "note": "",
    }
    project = store.get(pid)
    _auto_assign(cast, project, pool, avoid={cast["narrator"]["voice"], cast["unknown"]["voice"]})
    save_cast(pid, cast)
    return cast


def _auto_assign(cast: dict[str, Any], project: Any, pool: list[dict[str, Any]],
                 avoid: set[str]) -> None:
    used = {a for a in avoid if a}
    chars = cast.setdefault("characters", {})
    for c in getattr(project, "characters", []) or []:
        name = (c.name or "").strip()
        if not name:
            continue
        gender = str(getattr(c, "gender", "") or "")
        cand = [v for v in pool if not gender or str(v.get("gender") or "") == gender] or pool
        pick = next((v for v in cand if v.get("voice") not in used), cand[0] if cand else None)
        if not pick:
            continue
        used.add(str(pick.get("voice")))
        chars[name] = {"voice": str(pick.get("voice")), "speed": 1.0, "note": ""}


def _assignment_for(pid: str, cast: dict[str, Any], speaker: str) -> tuple[str, str, str, float] | None:
    if speaker == NARRATOR:
        row = cast.get("narrator") or {}
    elif speaker in (UNKNOWN, ""):
        row = cast.get("unknown") or {}
    else:
        row = (cast.get("characters") or {}).get(speaker)
    voice = str((row or {}).get("voice") or "").strip()
    speed = float((row or {}).get("speed") or 1.0)
    if voice:
        return (str(cast.get("provider") or ""), str(cast.get("model") or ""), voice, speed)

    if speaker in (NARRATOR, UNKNOWN, ""):
        return None

    # 新角色：按性别挑一个没被占用的声音，立刻写回 cast
    provider, model = str(cast.get("provider") or ""), str(cast.get("model") or "")
    pool = [v for v in voices_for(provider, model) if str(v.get("voice") or "").strip()]
    gender = _gender_of(store.get(pid), speaker)
    cand = [v for v in pool if not gender or str(v.get("gender") or "") == gender] or pool
    used = {str((v or {}).get("voice")) for v in (cast.get("characters") or {}).values()}
    pick = next((v for v in cand if v.get("voice") not in used), cand[0] if cand else None)
    if not pick:
        return None
    cast.setdefault("characters", {})[speaker] = {
        "voice": str(pick.get("voice")), "speed": 1.0, "note": "",
    }
    save_cast(pid, cast)
    return (provider, model, str(pick.get("voice")), 1.0)


def status() -> dict[str, Any]:
    tools = ffmpeg.locate()
    ready = [
        {"id": spec.id, "label": spec.label or spec.id}
        for spec in registry.all()
        if getattr(spec, "protocol", "openai") == "openai" and registry.has_key(spec.id)
    ]
    return {"ok": True, "ffmpeg": tools, "providers": ready,
            "voices": all_voices(), "concurrency": CONCURRENCY}


def script(pid: str, cid: str) -> dict[str, Any]:
    project = store.get(pid)
    text = store.read_chapter(pid, cid)
    segs = parse_speech(text, _names(project))
    speakers: dict[str, int] = {}
    for s in segs:
        speakers[s.speaker] = speakers.get(s.speaker, 0) + 1
    return {
        "chapter_id": cid,
        "segments": [s.to_dict() for s in segs],
        "speakers": [
            {"name": k, "count": v, "kind": "narration" if k == NARRATOR else "dialogue"}
            for k, v in speakers.items()
        ],
        "chars": _chars(segs),
        "cast": ensure_cast(pid),
    }


def chapter_state(pid: str, cid: str) -> dict[str, Any]:
    text = store.read_chapter(pid, cid)
    source_hash = _hash(text)
    manifest = load_manifest(pid, cid) or {}
    progress = read_progress(pid, cid)
    cast = ensure_cast(pid)
    base = chapter_dir(pid, cid)
    segs = []
    for s in manifest.get("segments") or []:
        path = base / str(s.get("file") or "")
        item = dict(s)
        item["path"] = str(path) if s.get("status") == "ok" and path.exists() else ""
        segs.append(item)
    audio = ""
    if manifest.get("audio"):
        cand = base / str(manifest["audio"])
        if cand.exists():
            audio = str(cand)
    return {
        "chapter_id": cid,
        "source_hash": source_hash,
        "stale": bool(manifest.get("source_hash")) and manifest.get("source_hash") != source_hash,
        "audio": audio,
        "duration": float(manifest.get("duration") or 0),
        "updated": int(manifest.get("updated") or 0),
        "segments": segs,
        "progress": progress,
        "running": _running.__contains__(f"{pid}:{cid}"),
        "cast": cast,
        "ffmpeg": ffmpeg.locate(),
        "chars": len(re.sub(r"\s+", "", text)),
    }


def start_chapter(pid: str, cid: str, force: bool = False) -> dict[str, Any]:
    project = store.get(pid)
    if project is None:
        raise ValueError("项目不存在")
    key = f"{pid}:{cid}"
    if key in _running:
        return {"ok": False, "code": "busy", "message": "这一章正在合成中"}
    text = store.read_chapter(pid, cid)
    if not text.strip():
        return {"ok": False, "code": "empty", "message": "这一章还没有正文"}
    cast = ensure_cast(pid)
    if not str((cast.get("narrator") or {}).get("voice") or "").strip():
        return {"ok": False, "code": "no_voice",
                "message": "还没有可用的音色：先在「音色」里选一个，或给厂商配上密钥"}
    segs = parse_speech(text, _names(project))
    _running.add(key)
    _tasks[key] = asyncio.create_task(_run(pid, cid, text, segs, cast, force))
    return {"ok": True, "total": len(segs), "chars": _chars(segs), "running": True}


async def _run(pid: str, cid: str, text: str, segs: list[Segment],
               cast: dict[str, Any], force: bool) -> None:
    key = f"{pid}:{cid}"
    base = chapter_dir(pid, cid)
    ensure_dir_safe(base)
    old = load_manifest(pid, cid) or {}
    old_by_index = {int(s.get("index", -1)): s for s in (old.get("segments") or [])}
    states: dict[int, dict[str, Any]] = {}
    counter = {"done": 0, "ok": 0, "failed": 0}
    started = int(time.time() * 1000)
    sem = asyncio.Semaphore(CONCURRENCY)

    def report(phase: str, speaker: str = "", message: str = "") -> None:
        write_progress(pid, cid, {
            "running": phase in ("synth", "concat"),
            "phase": phase,
            "done": counter["done"],
            "total": len(segs),
            "ok": counter["ok"],
            "failed": counter["failed"],
            "chars": _chars(segs),
            "speaker": speaker,
            "message": message,
            "started": started,
        })

    report("synth", message="准备中")

    async def one(seg: Segment) -> None:
        async with sem:
            prev = old_by_index.get(seg.index)
            file = f"s{seg.index:04d}.mp3"
            path = base / file
            state = {
                "index": seg.index, "hash": seg.hash, "kind": seg.kind,
                "speaker": seg.speaker, "text": seg.text,
                "start": seg.start, "end": seg.end,
                "file": file, "dur": 0.0, "status": "pending", "error": "",
            }
            states[seg.index] = state

            if (not force and prev and prev.get("hash") == seg.hash
                    and prev.get("status") == "ok" and path.exists()):
                state["status"] = "ok"
                state["dur"] = float(prev.get("dur") or 0)
                counter["done"] += 1
                counter["ok"] += 1
                report("synth", speaker=seg.speaker)
                return

            assign = _assignment_for(pid, cast, seg.speaker)
            if assign is None:
                state["status"] = "error"
                state["error"] = "没有可用音色"
                counter["done"] += 1
                counter["failed"] += 1
                report("synth", speaker=seg.speaker)
                return
            provider, model, voice, speed = assign
            try:
                data = await synth(provider_id=provider, model=model, voice=voice,
                                   text=seg.text, speed=speed)
                path.write_bytes(data)
                state["status"] = "ok"
                state["dur"] = await asyncio.to_thread(ffmpeg.probe_duration, str(path))
                counter["ok"] += 1
            except TtsError as exc:
                state["status"] = "error"
                state["error"] = str(exc)
                counter["failed"] += 1
            except Exception as exc:  # noqa: BLE001 - 单段失败不能拖垮整章
                state["status"] = "error"
                state["error"] = str(exc)
                counter["failed"] += 1
            counter["done"] += 1
            report("synth", speaker=seg.speaker)

    try:
        await asyncio.gather(*(one(s) for s in segs))

        ok_files = [str(base / states[s.index]["file"]) for s in segs
                    if states.get(s.index, {}).get("status") == "ok"]
        audio_name, duration = "", 0.0
        if ok_files and ffmpeg.locate()["ready"]:
            report("concat", message=f"正在拼接 {len(ok_files)} 段")
            out = base / "chapter.mp3"
            ok, msg = await asyncio.to_thread(ffmpeg.concat, ok_files, str(out))
            if ok:
                audio_name = "chapter.mp3"
                duration = await asyncio.to_thread(ffmpeg.probe_duration, str(out))
            else:
                report("concat", message=f"拼接失败：{msg}")

        manifest = {
            "version": 1,
            "chapter_id": cid,
            "source_hash": _hash(text),
            "cast_hash": _hash(json.dumps(cast, ensure_ascii=False, sort_keys=True)),
            "audio": audio_name,
            "duration": duration,
            "segments": [states[i] for i in sorted(states)],
        }
        save_manifest(pid, cid, manifest)
        report("done" if counter["failed"] == 0 else "partial",
               message="完成" if counter["failed"] == 0 else f"{counter['failed']} 段失败，可单独重试")
    except Exception as exc:  # noqa: BLE001
        report("error", message=str(exc))
    finally:
        _running.discard(key)
        _tasks.pop(key, None)
        prog = read_progress(pid, cid)
        prog["running"] = False
        write_progress(pid, cid, prog)


async def run_segment(pid: str, cid: str, index: int) -> dict[str, Any]:
    text = store.read_chapter(pid, cid)
    segs = parse_speech(text, _names(store.get(pid)))
    if index < 0 or index >= len(segs):
        return {"ok": False, "message": f"第 {index} 段不存在（正文可能改过了）"}
    seg = segs[index]
    cast = ensure_cast(pid)
    assign = _assignment_for(pid, cast, seg.speaker)
    if assign is None:
        return {"ok": False, "message": "这个角色还没有可用音色"}
    provider, model, voice, speed = assign
    base = chapter_dir(pid, cid)
    ensure_dir_safe(base)
    file = f"s{index:04d}.mp3"
    path = base / file
    try:
        data = await synth(provider_id=provider, model=model, voice=voice,
                           text=seg.text, speed=speed)
    except TtsError as exc:
        return {"ok": False, "code": exc.code, "message": str(exc)}
    path.write_bytes(data)
    dur = await asyncio.to_thread(ffmpeg.probe_duration, str(path))
    manifest = load_manifest(pid, cid) or {"chapter_id": cid, "segments": []}
    rows = [s for s in (manifest.get("segments") or []) if int(s.get("index", -1)) != index]
    rows.append({"index": index, "hash": seg.hash, "kind": seg.kind, "speaker": seg.speaker,
                 "text": seg.text, "start": seg.start, "end": seg.end,
                 "file": file, "dur": dur, "status": "ok"})
    rows.sort(key=lambda s: int(s.get("index", 0)))
    manifest["segments"] = rows
    manifest["source_hash"] = _hash(text)
    save_manifest(pid, cid, manifest)
    await _reconcat(pid, cid, manifest)
    return {"ok": True, "index": index, "path": str(path), "dur": dur}


async def _reconcat(pid: str, cid: str, manifest: dict[str, Any]) -> None:
    if not ffmpeg.locate()["ready"]:
        return
    base = chapter_dir(pid, cid)
    files = [str(base / str(s.get("file"))) for s in (manifest.get("segments") or [])
             if s.get("status") == "ok" and (base / str(s.get("file"))).exists()]
    if not files:
        return
    out = base / "chapter.mp3"
    ok, _ = await asyncio.to_thread(ffmpeg.concat, files, str(out))
    if ok:
        manifest["audio"] = "chapter.mp3"
        manifest["duration"] = await asyncio.to_thread(ffmpeg.probe_duration, str(out))
        save_manifest(pid, cid, manifest)


async def preview(pid: str, *, text: str, voice: str = "", provider: str = "",
                  model: str = "", speed: float = 1.0) -> dict[str, Any]:
    cast = ensure_cast(pid)
    p = provider or str(cast.get("provider") or "")
    m = model or str(cast.get("model") or "")
    v = voice or str((cast.get("narrator") or {}).get("voice") or "")
    if not v:
        return {"ok": False, "code": "no_voice", "message": "还没有可用的音色"}
    folder = audio_root(pid) / "preview"
    ensure_dir_safe(folder)
    key = hashlib.sha1(f"{p}|{m}|{v}|{speed}|{text}".encode("utf-8")).hexdigest()
    path = folder / f"{key}.mp3"
    if not path.exists():
        try:
            data = await synth(provider_id=p, model=m, voice=v, text=text, speed=speed)
        except TtsError as exc:
            return {"ok": False, "code": exc.code, "message": str(exc)}
        path.write_bytes(data)
    dur = await asyncio.to_thread(ffmpeg.probe_duration, str(path))
    return {"ok": True, "path": str(path), "dur": dur, "cached": True}


async def export_chapter(pid: str, cid: str, fmt: str = "mp3") -> dict[str, Any]:
    manifest = load_manifest(pid, cid)
    if not manifest:
        return {"ok": False, "message": "这一章还没合成过"}
    base = chapter_dir(pid, cid)
    src = base / str(manifest.get("audio") or "")
    if manifest.get("audio") and src.exists():
        return {"ok": True, "path": str(src)}
    files = [str(base / str(s.get("file"))) for s in (manifest.get("segments") or [])
             if s.get("status") == "ok" and (base / str(s.get("file"))).exists()]
    if not files:
        return {"ok": False, "message": "没有可导出的音频"}
    out = base / f"chapter.{fmt if fmt in ('mp3', 'm4a') else 'mp3'}"
    ok, msg = await asyncio.to_thread(ffmpeg.concat, files, str(out))
    return {"ok": True, "path": str(out)} if ok else {"ok": False, "message": msg}


async def export_book(pid: str, fmt: str = "mp3") -> dict[str, Any]:
    project = store.get(pid)
    if project is None:
        return {"ok": False, "message": "项目不存在"}
    folder = audio_root(pid) / "exports"
    ensure_dir_safe(folder)
    files: list[str] = []
    missing: list[str] = []
    for ch in project.ordered():
        manifest = load_manifest(pid, ch.id) or {}
        if not manifest.get("audio"):
            missing.append(ch.display if hasattr(ch, "display") else ch.title)
            continue
        f = chapter_dir(pid, ch.id) / str(manifest["audio"])
        if f.exists():
            files.append(str(f))
    if not files:
        return {"ok": False, "message": "还没有可导出的章节"}
    safe_title = re.sub(r'[\\/:*?"<>|]', "_", project.title or pid)
    out = folder / f"{safe_title}.{fmt if fmt in ('mp3', 'm4a') else 'mp3'}"
    ok, msg = await asyncio.to_thread(ffmpeg.concat, files, str(out), 0.8)
    if not ok:
        return {"ok": False, "message": msg}
    return {"ok": True, "path": str(out), "chapters": len(files), "missing": missing,
            "duration": await asyncio.to_thread(ffmpeg.probe_duration, str(out))}


def delete_chapter(pid: str, cid: str) -> None:
    folder = chapter_dir(pid, cid)
    if folder.exists():
        import shutil
        shutil.rmtree(folder, ignore_errors=True)
    _running.discard(f"{pid}:{cid}")


def _unused(_: Path) -> None:  # pragma: no cover - 保留 import 供类型提示
    _ = Path
