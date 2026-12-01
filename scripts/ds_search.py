"""DeepSeek 官方联网搜索（/v1/tools/search）与抓取（/v1/tools/fetch）探针。

凭据来源优先级：
  1. `--key`（显式给）
  2. 环境变量 `DEEPSEEK_API_KEY`
  3. JetHub 凭据库 `data/config/key/credentials.yaml` 的 `refs.DEEPSEEK_API_KEY`
     —— 也就是 WorkBuddy 宿主那套账号体系里存着的官方 key。

用法：
    python scripts/ds_search.py balance
    python scripts/ds_search.py search "DeepSeek V4 发布" -n 5 --content
    python scripts/ds_search.py fetch https://api-docs.deepseek.com/zh-cn/guides/search

计费（官方口径）：Search / Fetch 均按**成功请求次数**计费，5 元 / 1000 次；
请求失败、无结果、超时都不计费，`count` 不影响单价。
所以 402 Insufficient Balance 是唯一需要充值的硬墙，不是权限问题。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

BASE = "https://api.deepseek.com"
DEFAULT_CRED = Path(r"<HARNESS_ROOT>/1/jethub/data/config/key/credentials.yaml")


def resolve_key(explicit: str | None, cred: Path) -> str:
    """按优先级取 key；取不到就带着可执行的提示退出。"""
    if explicit:
        return explicit.strip()
    env = os.environ.get("DEEPSEEK_API_KEY", "").strip()
    if env:
        return env
    if cred.is_file():
        text = cred.read_text(encoding="utf-8", errors="replace")
        m = re.search(r"^\s*DEEPSEEK_API_KEY:\s*(\S+)\s*$", text, re.M)
        if m:
            return m.group(1).strip().strip("'\"")
    sys.exit(
        "找不到 DeepSeek key：请设 env DEEPSEEK_API_KEY，或用 --key / --cred 指定。\n"
        f"（默认尝试过：{cred}）"
    )


def call(path: str, key: str, payload: dict | None = None, timeout: float = 40.0) -> tuple[int, dict]:
    """发一次请求，返回 (status, body)。HTTP 错误也当正常返回，交给上层判读。"""
    data = None if payload is None else json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(
        BASE + path,
        data=data,
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
        method="GET" if payload is None else "POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", "replace")
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            body = {"error": {"message": raw[:300]}}
        return exc.code, body


def explain(status: int, body: dict) -> str:
    """把官方错误码翻成下一步动作，别让人对着 402 猜。"""
    err = (body or {}).get("error") or {}
    msg = err.get("message") or json.dumps(body, ensure_ascii=False)[:200]
    hints = {
        401: "key 无效 —— 凭据本身不对，不是余额问题。",
        402: "余额不足 —— key 有效，去 platform.deepseek.com 充值；"
             "Search/Fetch 都是 5 元/1000 次成功请求。",
        403: "Fetch 被安全策略拒绝（目标站点不允许抓取）。",
        404: "Fetch 拿不到可提取正文（站点拦截 / 内容类型不支持）。",
        429: "超过账号级 QPS（Search 100 / Fetch 25），等一会儿重试。",
    }
    hint = hints.get(status)
    return f"HTTP {status}: {msg}" + (f"\n  ⇒ {hint}" if hint else "")


def cmd_balance(args: argparse.Namespace, key: str) -> int:
    status, body = call("/user/balance", key)
    if status != 200:
        print(explain(status, body))
        return 1
    available = body.get("is_available")
    print(f"is_available: {available}")
    for info in body.get("balance_infos") or []:
        print(
            f"  {info.get('currency')}: total={info.get('total_balance')} "
            f"granted={info.get('granted_balance')} topped_up={info.get('topped_up_balance')}"
        )
    return 0 if available else 2


def cmd_search(args: argparse.Namespace, key: str) -> int:
    payload: dict = {"query": args.query, "count": args.count, "need_content": args.content}
    if args.ori_question:
        payload["ori_question"] = args.ori_question
    status, body = call("/v1/tools/search", key, payload)
    if status != 200:
        print(explain(status, body))
        return 1
    results = body.get("results") or []
    if args.json:
        print(json.dumps(body, ensure_ascii=False, indent=2))
        return 0
    print(f"{len(results)} 条结果")
    for i, item in enumerate(results, 1):
        score = item.get("rerank_score")
        auth = item.get("authority")
        print(f"\n[{i}] {item.get('title')}")
        print(f"    {item.get('url')}")
        print(f"    score={score} authority={auth} date={item.get('date')} site={item.get('site_name')}")
        print(f"    {item.get('summary') or item.get('snippet') or ''}")
        if args.content and item.get("content"):
            print("    --- content ---")
            print("    " + item["content"][: args.content_chars].replace("\n", "\n    "))
    return 0


def cmd_fetch(args: argparse.Namespace, key: str) -> int:
    status, body = call("/v1/tools/fetch", key, {"url": args.url})
    if status != 200:
        print(explain(status, body))
        return 1
    if args.json:
        print(json.dumps(body, ensure_ascii=False, indent=2))
        return 0
    print(f"# {body.get('title')}\n")
    text = body.get("content") or ""
    print(text if args.chars <= 0 else text[: args.chars])
    if args.chars > 0 and len(text) > args.chars:
        print(f"\n…（共 {len(text)} 字，已截断）")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="DeepSeek /v1/tools/search 与 /v1/tools/fetch 探针")
    p.add_argument("--key", help="显式指定 API key（默认读环境变量或 JetHub 凭据库）")
    p.add_argument("--cred", default=str(DEFAULT_CRED), help="JetHub credentials.yaml 路径")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("balance", help="查余额（is_available 为 false 时搜索必然 402）")

    s = sub.add_parser("search", help="网页搜索")
    s.add_argument("query")
    s.add_argument("-n", "--count", type=int, default=10, help="1~50，默认 10")
    s.add_argument("--content", action="store_true", help="请求网页正文（need_content）")
    s.add_argument("--content-chars", type=int, default=800, help="正文打印字数上限")
    s.add_argument("--ori-question", help="触发搜索的原始问题，帮助理解意图")
    s.add_argument("--json", action="store_true")

    f = sub.add_parser("fetch", help="抓取单页为 Markdown")
    f.add_argument("url")
    f.add_argument("--chars", type=int, default=3000, help="打印字数上限，0 表示全部")
    f.add_argument("--json", action="store_true")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    key = resolve_key(args.key, Path(args.cred))
    return {"balance": cmd_balance, "search": cmd_search, "fetch": cmd_fetch}[args.cmd](args, key)


if __name__ == "__main__":
    raise SystemExit(main())
