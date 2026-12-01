"""轨迹：把每一步的输入输出记下来，能回答「它当时为什么这么做」。

只记结构化摘要 —— 完整 prompt 截断到 2000 字，响应截断到 4000 字，
够复盘且不会把磁盘写爆。存成 jsonl，一行一步，追加写，不怕中途崩。
"""

from __future__ import annotations

import json
import time
import uuid
from pathlib import Path
from typing import Any

TRACE_DIR = ".trace"
MAX_PROMPT = 2000
MAX_RESPONSE = 4000


def new_run_id() -> str:
    return time.strftime("%m%d%H%M%S") + "-" + uuid.uuid4().hex[:6]


def _dir(project_root: Path) -> Path:
    d = project_root / TRACE_DIR
    d.mkdir(parents=True, exist_ok=True)
    return d


class Tracer:
    """一次运行的轨迹。用法：

        t = Tracer(root, "ab12cd")
        t.step(role="director", model="...", prompt=..., response=..., ms=1200)
    """

    def __init__(self, project_root: Path, run_id: str | None = None) -> None:
        self.root = project_root
        self.run_id = run_id or new_run_id()
        self.path = _dir(project_root) / f"{self.run_id}.jsonl"
        self.seq = 0
        self.started = time.time()
        self.total_in = 0
        self.total_out = 0
        self._write({"type": "start", "at": self.started})

    def _write(self, payload: dict[str, Any]) -> None:
        payload.setdefault("ts", time.time())
        payload.setdefault("run", self.run_id)
        with self.path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(payload, ensure_ascii=False) + "\n")

    def step(
        self,
        *,
        role: str,
        model: str = "",
        prompt: str = "",
        response: str = "",
        tools: list[str] | None = None,
        usage: dict[str, Any] | None = None,
        ms: int = 0,
        note: str = "",
    ) -> None:
        self.seq += 1
        u = usage or {}
        self.total_in += int(u.get("input_tokens") or 0)
        self.total_out += int(u.get("output_tokens") or 0)
        self._write({
            "type": "step",
            "seq": self.seq,
            "role": role,
            "model": model,
            "ms": ms,
            "in": u.get("input_tokens", 0),
            "out": u.get("output_tokens", 0),
            "cached": u.get("cached_tokens", 0),
            "tools": tools or [],
            "prompt": (prompt or "")[:MAX_PROMPT],
            "response": (response or "")[:MAX_RESPONSE],
            "note": note,
        })

    def finish(self, verdict: str = "") -> str:
        self._write({
            "type": "end",
            "at": time.time(),
            "elapsed_ms": int((time.time() - self.started) * 1000),
            "steps": self.seq,
            "total_in": self.total_in,
            "total_out": self.total_out,
            "verdict": verdict,
        })
        return self.run_id


def list_runs(project_root: Path, limit: int = 30) -> list[dict[str, Any]]:
    d = project_root / TRACE_DIR
    if not d.exists():
        return []
    out: list[dict[str, Any]] = []
    for f in sorted(d.glob("*.jsonl"), key=lambda p: p.stat().st_mtime, reverse=True)[:limit]:
        summary = {"run": f.stem, "steps": 0, "total_in": 0, "total_out": 0,
                   "elapsed_ms": 0, "verdict": "", "roles": []}
        roles: set[str] = set()
        try:
            for line in f.read_text(encoding="utf-8").splitlines():
                try:
                    ev = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if ev.get("type") == "step":
                    summary["steps"] += 1
                    if ev.get("role"):
                        roles.add(ev["role"])
                elif ev.get("type") == "end":
                    summary["total_in"] = ev.get("total_in", 0)
                    summary["total_out"] = ev.get("total_out", 0)
                    summary["elapsed_ms"] = ev.get("elapsed_ms", 0)
                    summary["verdict"] = ev.get("verdict", "")
        except OSError:
            continue
        summary["roles"] = sorted(roles)
        out.append(summary)
    return out


def read_run(project_root: Path, run_id: str) -> list[dict[str, Any]]:
    path = project_root / TRACE_DIR / f"{run_id}.jsonl"
    if not path.exists() or "/" in run_id or "\\" in run_id or ".." in run_id:
        return []
    events: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return events
