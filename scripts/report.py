"""生成完毕后的体检：字数、摘要覆盖、伏笔、token 消耗。"""

from __future__ import annotations

import json
import sqlite3
import urllib.request
from pathlib import Path

BASE = "http://127.0.0.1:8787"
TOKEN = "<DEV_TOKEN_PLACEHOLDER>"
ROOT = Path(__file__).resolve().parent.parent
PID_FILE = ROOT / ".runtime" / "pid.txt"
DB = ROOT / ".runtime" / "data" / "snevol.db"


def api(path: str):
    req = urllib.request.Request(
        BASE + path, headers={"x-snevol-token": TOKEN, "content-type": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read().decode("utf-8"))


def main() -> None:
    pid = PID_FILE.read_text(encoding="utf-8").strip()
    project = api(f"/v1/projects/{pid}")["project"]
    chapters = sorted(project["chapters"], key=lambda c: c["order"])

    words = [c["words"] for c in chapters]
    total = sum(words)
    with_summary = sum(1 for c in chapters if c.get("summary"))

    print(f"《{project['title']}》  {project.get('genre','')}")
    print(f"前提：{project.get('premise','')}")
    print(f"全书进展：{project.get('logline','')[:120]}")
    print()
    print(f"章节 {len(chapters)} 章 / 总字数 {total}")
    if words:
        print(f"单章 {min(words)}–{max(words)} 字，平均 {total // len(words)} 字")
    print(f"摘要覆盖 {with_summary}/{len(chapters)}")
    print()
    print("伏笔：")
    for d in project.get("debts", []):
        state = "已收@" + d["resolved"] if d.get("resolved") else "未收"
        print(f"  [{d['id']}] {d['name']}  埋{d.get('planted','?')} → 期{d.get('due','?')}  {state}")
    print()
    print("角色：")
    for c in project.get("characters", []):
        print(f"  {c['name']}（{c.get('role','')}）{c.get('desc','')[:40]}")

    print()
    print("逐章：")
    for c in chapters:
        print(f"  {c['id']} {c['title']:10s} {c['words']:5d}字  {'摘' if c.get('summary') else '—'}")

    if DB.exists():
        conn = sqlite3.connect(DB)
        row = conn.execute(
            "SELECT COUNT(*), SUM(input_tokens), SUM(output_tokens), SUM(cost_usd),"
            " SUM(CASE WHEN ok=0 THEN 1 ELSE 0 END) FROM llm_runs"
        ).fetchone()
        print()
        print(f"请求 {row[0]} 次，失败 {row[4] or 0} 次，"
              f"输入 {row[1] or 0} token，输出 {row[2] or 0} token")
        per = conn.execute(
            "SELECT task, COUNT(*), SUM(input_tokens), SUM(output_tokens)"
            " FROM llm_runs GROUP BY task ORDER BY SUM(input_tokens) DESC LIMIT 6"
        ).fetchall()
        for t in per:
            print(f"  {t[0]:18s} {t[1]:3d}次  in={t[2] or 0:7d} out={t[3] or 0:7d}")


if __name__ == "__main__":
    main()
