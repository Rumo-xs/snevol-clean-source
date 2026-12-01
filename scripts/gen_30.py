"""30 章全量生成：走真实引擎接口，不绕过任何一层。

用法：
    python scripts/gen_30.py --limit 2      # 先试两章
    python scripts/gen_30.py                # 跑完 30 章
    python scripts/gen_30.py --from 12      # 从第 12 章续跑
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

BASE = "http://127.0.0.1:8787"
TOKEN = "<DEV_TOKEN_PLACEHOLDER>"
MODEL = "jethub/buddy-ds-v41-flash"
PID_FILE = Path(__file__).resolve().parent.parent / ".runtime" / "pid.txt"
LOG = Path(__file__).resolve().parent.parent / ".runtime" / "gen_log.txt"

TITLES = [
    "雨夜急诊", "三号床的病人", "认出来了", "你瘦了", "未婚夫的晚餐",
    "病历上的名字", "走廊尽头", "旧照片", "你为什么要回来", "手术同意书",
    "苏念来了", "八年前的雨", "林母的电话", "电梯里的三十秒", "他晕倒了",
    "确诊", "周砚的条件", "手腕上的疤", "她哭了", "两张车票",
    "真相的一半", "苏念的告白", "退婚", "那场事故", "她跪下来",
    "手术", "周砚的底牌", "三个月的约定", "春天来了", "尾声·春深",
]

TARGET_WORDS = 3300


def log(msg: str) -> None:
    line = f"[{time.strftime('%H:%M:%S')}] {msg}"
    print(line, flush=True)
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as f:
        f.write(line + "\n")


def api(method: str, path: str, body: dict | None = None, timeout: float = 60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        BASE + path, data=data, method=method,
        headers={"x-snevol-token": TOKEN, "content-type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read().decode("utf-8")
    return json.loads(raw) if raw else {}


def stream_write(pid: str, cid: str, instruction: str) -> tuple[str, dict]:
    body = json.dumps({
        "messages": [{"role": "user", "content": instruction}],
        "task": "write",
        "project_id": pid,
        "chapter_id": cid,
        "model": MODEL,
        "max_tokens": 32000,
        "temperature": 0.85,
    }).encode()
    req = urllib.request.Request(
        BASE + "/v1/llm/stream", data=body,
        headers={"x-snevol-token": TOKEN, "content-type": "application/json"},
    )
    parts: list[str] = []
    usage: dict = {}
    context_chars = 0
    reasoning_chars = 0
    with urllib.request.urlopen(req, timeout=300) as r:
        for raw in r:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            try:
                ev = json.loads(line[5:].strip())
            except json.JSONDecodeError:
                continue
            t = ev.get("type")
            if t == "delta":
                parts.append(ev.get("text", ""))
            elif t == "reasoning":
                reasoning_chars += len(ev.get("text", ""))
            elif t == "usage":
                usage = ev.get("usage") or {}
            elif t == "context":
                context_chars = ev.get("total_chars", 0)
            elif t == "error":
                raise RuntimeError(ev.get("message", "unknown"))
            elif t == "done":
                break
    return "".join(parts), {"usage": usage, "context_chars": context_chars,
                            "reasoning_chars": reasoning_chars}


def wait_summary(pid: str, cid: str, timeout: float = 90) -> str:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            p = api("GET", f"/v1/projects/{pid}")["project"]
        except Exception:
            time.sleep(2)
            continue
        ch = next((c for c in p["chapters"] if c["id"] == cid), None)
        if ch and ch.get("summary"):
            return ch["summary"]
        time.sleep(2)
    return ""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=30)
    ap.add_argument("--from", dest="start", type=int, default=1)
    args = ap.parse_args()

    pid = PID_FILE.read_text(encoding="utf-8").strip()
    project = api("GET", f"/v1/projects/{pid}")["project"]
    log(f"项目 {project['title']} ({pid}) 已有 {len(project['chapters'])} 章")

    existing = {c["title"]: c for c in project["chapters"]}
    total_words = 0
    total_sec = 0.0
    done = 0

    for idx in range(args.start, min(args.start + args.limit, len(TITLES) + 1)):
        title = TITLES[idx - 1]
        ch = existing.get(title)
        if ch is None:
            ch = api("POST", f"/v1/projects/{pid}/chapters", {"title": title, "volume": 1 if idx <= 15 else 2})["chapter"]
        cid = ch["id"]

        if ch.get("words", 0) > 200:
            log(f"第{idx:02d}章 {title} 已有 {ch['words']} 字，跳过")
            continue

        t0 = time.time()
        instruction = (
            f"写第 {idx} 章《{title}》，约 {TARGET_WORDS} 字。\n"
            f"这是全书第 {idx}/30 章（第 {1 if idx <= 15 else 2} 卷）。\n"
            "接着上一章结尾往下写，不要复述前情，不要写章节标题，不要写作者的话。"
        )
        try:
            text, meta = stream_write(pid, cid, instruction)
        except (urllib.error.URLError, RuntimeError, TimeoutError) as exc:
            log(f"第{idx:02d}章 生成失败：{exc}")
            continue

        chars = len(text.replace("\n", "").replace(" ", ""))
        for attempt in range(3):
            if chars >= 1200:
                break
            log(f"第{idx:02d}章 只出 {chars} 字（思维链 {meta.get('reasoning_chars',0)} 字），"
                f"第 {attempt + 1} 次重试…")
            try:
                text, meta = stream_write(pid, cid, instruction)
                chars = len(text.replace("\n", "").replace(" ", ""))
            except Exception as exc:  # noqa: BLE001
                log(f"第{idx:02d}章 重试失败：{exc}")
        if chars < 500:
            log(f"第{idx:02d}章 三次都没出正文，跳过（思维链 {meta.get('reasoning_chars',0)} 字）")
            continue

        api("PUT", f"/v1/projects/{pid}/chapters/{cid}", {"content": text})
        summary = wait_summary(pid, cid)
        elapsed = time.time() - t0
        total_words += chars
        total_sec += elapsed
        done += 1

        usage = meta.get("usage") or {}
        log(
            f"第{idx:02d}章 {title} | {chars}字 | {elapsed:.0f}s | "
            f"上下文{meta.get('context_chars',0)}字 | "
            f"in={usage.get('input_tokens',0)} out={usage.get('output_tokens',0)} "
            f"思维链{meta.get('reasoning_chars',0)} | 摘要 {len(summary)} 字"
        )

    if done:
        log(f"— 本批 {done} 章，{total_words} 字，平均 {total_words // done} 字/章，用时 {total_sec/60:.1f} 分钟")
    return 0


if __name__ == "__main__":
    sys.exit(main())
