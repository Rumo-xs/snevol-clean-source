"""ffmpeg / ffprobe 的定位与调用（Python 侧）。

与 Dart 侧 `engine_dart/lib/src/tts_ffmpeg.dart` 同一套探测顺序与同一份
配置文件（`<home>/data/config/ffmpeg.json`），这样用户只配一次。
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path
from typing import Any

from ..paths import CACHE_DIR, CONFIG_DIR, HOME_DIR, PROJECTS_DIR


def config_path() -> Path:
    return CONFIG_DIR / "ffmpeg.json"


def _read_config() -> dict[str, str]:
    try:
        data = json.loads(config_path().read_text(encoding="utf-8"))
        return {str(k): str(v or "") for k, v in data.items()} if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def save_paths(ffmpeg: str = "", ffprobe: str = "", ffplay: str = "") -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    tmp = config_path().with_suffix(".tmp")
    tmp.write_text(json.dumps(
        {"ffmpeg": ffmpeg, "ffprobe": ffprobe, "ffplay": ffplay},
        ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(config_path())


def _sibling(exe: Path, base: str) -> str:
    cand = exe.parent / (base + (".exe" if exe.suffix.lower() == ".exe" else ""))
    return str(cand) if cand.exists() else ""


def locate() -> dict[str, Any]:
    import os

    cfg = _read_config()
    candidates: list[str] = []
    env = os.environ.get("SNEVOL_FFMPEG", "").strip()
    if env:
        candidates.append(env)
    if cfg.get("ffmpeg"):
        candidates.append(cfg["ffmpeg"])

    for raw in candidates:
        p = Path(raw)
        if p.is_file():
            return {
                "ffmpeg": str(p),
                "ffprobe": _sibling(p, "ffprobe") or cfg.get("ffprobe", ""),
                "ffplay": _sibling(p, "ffplay") or cfg.get("ffplay", ""),
                "ready": True,
            }
        exe = p / ("ffmpeg.exe" if os.name == "nt" else "ffmpeg")
        if exe.exists():
            return {
                "ffmpeg": str(exe),
                "ffprobe": _sibling(exe, "ffprobe"),
                "ffplay": _sibling(exe, "ffplay"),
                "ready": True,
            }

    which = shutil.which("ffmpeg")
    if which:
        p = Path(which)
        return {
            "ffmpeg": str(p),
            "ffprobe": shutil.which("ffprobe") or _sibling(p, "ffprobe"),
            "ffplay": shutil.which("ffplay") or _sibling(p, "ffplay"),
            "ready": True,
        }

    for root in (
        HOME_DIR / "tools" / "ffmpeg" / "bin",
        PROJECTS_DIR.parent / "tool" / "ffmpeg" / "bin",
    ):
        exe = root / ("ffmpeg.exe" if os.name == "nt" else "ffmpeg")
        if exe.exists():
            return {
                "ffmpeg": str(exe),
                "ffprobe": _sibling(exe, "ffprobe"),
                "ffplay": _sibling(exe, "ffplay"),
                "ready": True,
            }

    return {"ffmpeg": "", "ffprobe": "", "ffplay": "", "ready": False}


def run(args: list[str], timeout: float = 300) -> tuple[bool, str]:
    tools = locate()
    if not tools["ffmpeg"]:
        return False, "找不到 ffmpeg"
    try:
        proc = subprocess.run(
            [tools["ffmpeg"], *args],
            capture_output=True, timeout=timeout,
            text=True, encoding="utf-8", errors="replace",
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return False, str(exc)
    if proc.returncode != 0:
        tail = (proc.stderr or "")[-400:]
        return False, tail or f"ffmpeg 退出码 {proc.returncode}"
    return True, proc.stdout or ""


def probe_duration(path: str) -> float:
    tools = locate()
    if not tools["ffprobe"]:
        return 0.0
    try:
        proc = subprocess.run(
            [tools["ffprobe"], "-v", "error", "-show_entries", "format=duration",
             "-of", "default=nw=1:nk=1", path],
            capture_output=True, timeout=20, text=True,
            encoding="utf-8", errors="replace",
        )
        return float((proc.stdout or "").strip() or 0)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 0.0


def concat(files: list[str], out_path: str, gap: float = 0.35) -> tuple[bool, str]:
    if not files:
        return False, "没有可拼接的音频"
    tmp = CACHE_DIR / "tts"
    tmp.mkdir(parents=True, exist_ok=True)
    stamp = str(int(__import__("time").time() * 1000))
    list_file = tmp / f"concat-{stamp}.txt"

    silence = ""
    if gap > 0.05:
        silence = str(tmp / f"silence-{gap:.2f}.mp3")
        if not Path(silence).exists():
            ok, _ = run(["-y", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                         "-t", f"{gap:.2f}", "-q:a", "9", silence])
            if not ok:
                silence = ""

    def q(p: str) -> str:
        return p.replace("\\", "/").replace("'", "'\\''")

    lines: list[str] = []
    for i, f in enumerate(files):
        lines.append(f"file '{q(f)}'")
        if silence and i != len(files) - 1:
            lines.append(f"file '{q(silence)}'")
    list_file.write_text("\n".join(lines), encoding="utf-8")

    Path(out_path).parent.mkdir(parents=True, exist_ok=True)
    args = ["-y", "-f", "concat", "-safe", "0", "-i", str(list_file),
            "-ar", "44100", "-ac", "1"]
    if out_path.lower().endswith(".m4a"):
        args += ["-c:a", "aac", "-b:a", "96k"]
    else:
        args += ["-c:a", "libmp3lame", "-b:a", "128k"]
    args.append(out_path)
    ok, msg = run(args)
    try:
        list_file.unlink()
    except OSError:
        pass
    return ok, msg
