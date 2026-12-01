"""逐章抽取事实（补跑历史章节）。后台跑，可重复执行。"""

from __future__ import annotations

import json
import sys
import time
import urllib.request

BASE = "http://127.0.0.1:8787"
TOKEN = "<DEV_TOKEN_PLACEHOLDER>"


def post(path: str, timeout: float = 180):
    req = urllib.request.Request(
        BASE + path, data=b"", method="POST",
        headers={"x-snevol-token": TOKEN, "content-type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def main() -> int:
    pid = sys.argv[1] if len(sys.argv) > 1 else "project-09635"
    start = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    end = int(sys.argv[3]) if len(sys.argv) > 3 else 30

    t0 = time.time()
    for i in range(start, end + 1):
        cid = f"ch{i:03d}"
        try:
            d = post(f"/v1/projects/{pid}/chapters/{cid}/facts")
            n = len(d.get("facts", []))
            vs = len(d.get("violations", []))
            print(f"{cid} 抽出 {n:2d} 条  累计冲突 {vs}", flush=True)
        except Exception as exc:  # noqa: BLE001
            print(f"{cid} 失败 {str(exc)[:70]}", flush=True)
    print(f"完成，用时 {time.time() - t0:.0f}s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
