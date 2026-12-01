"""用 WorkBuddy 账号凭据直接调用它自己的联网搜索后端。

链路（从 WorkBuddy 客户端产物里挖出来的，不是猜的）：
    CodeBuddy/WorkBuddy 客户端 → POST https://copilot.tencent.com/agenttool/v1/search
    鉴权 = Buddy 账号的 access_token（issuer: www.codebuddy.cn/auth/realms/copilot）

⚠️ 这条通道**不是** DeepSeek 官方 /v1/tools/search：
    - 拿同一个 token 打 https://api.deepseek.com → 401 Authentication Fails
    - copilot.tencent.com 是腾讯侧网关，WorkBuddy 的 ds 模型也从这里过
      （对应代码常量 CODEBUDDY.endpoint = "https://copilot.tencent.com"）

凭据来源：JetHub 凭据库的 `refs.BUDDY_ACCOUNT_*`（JSON 里带 access_token）。
多账号时按 exp 倒序，优先用离过期最远的一支；`--token` 可显式指定。

用法：
    python scripts/wb_search.py "DeepSeek V4 发布" -n 5
    python scripts/wb_search.py "V4 发布" -n 8 --domains deepseek.com --json
    python scripts/wb_search.py --list-accounts
"""

from __future__ import annotations

import argparse
import base64
import json
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

ENDPOINT = "https://copilot.tencent.com/agenttool/v1/search"
DEFAULT_CRED = Path(r"<HARNESS_ROOT>/1/jethub/data/config/key/credentials.yaml")
JWT_RE = re.compile(r"eyJ[A-Za-z0-9_\-]{20,}\.[A-Za-z0-9_\-]{20,}\.[A-Za-z0-9_\-]{10,}")


def decode_payload(token: str) -> dict:
    part = token.split(".")[1]
    part += "=" * (-len(part) % 4)
    try:
        return json.loads(base64.urlsafe_b64decode(part))
    except Exception:
        return {}


def collect_tokens(cred: Path) -> list[dict]:
    """从凭据库捞出所有 Buddy 账号 token（去重，按过期时间倒序）。

    YAML 是手写风格、值里带引号又跨行，不引入 pyyaml 也能靠 JWT 结构稳定取到。
    """
    if not cred.is_file():
        sys.exit(f"凭据库不存在：{cred}")
    text = cred.read_text(encoding="utf-8", errors="replace")
    seen: set[str] = set()
    out: list[dict] = []
    for tok in JWT_RE.findall(text):
        if tok in seen:
            continue
        seen.add(tok)
        pl = decode_payload(tok)
        if "codebuddy.cn" not in str(pl.get("iss") or ""):
            continue  # 只要 codebuddy/copilot realm 的，跳过其它 JWT
        out.append({
            "nickname": pl.get("nickname") or "(未命名)",
            "sub": pl.get("sub"),
            "exp": int(pl.get("exp") or 0),
            "token": tok,
        })
    out.sort(key=lambda x: -x["exp"])
    return out


def pick_token(items: list[dict], explicit: str | None) -> dict:
    if explicit:
        return {"nickname": "(--token)", "exp": 0, "token": explicit}
    if not items:
        sys.exit("凭据库里没有可用的 Buddy token（找 BUDDY_ACCOUNT_* 的 access_token）。")
    now = int(time.time())
    alive = [x for x in items if x["exp"] > now]
    return (alive or items)[0]


def search(query: str, token: str, max_results: int = 5,
           allowed_domains: list[str] | None = None,
           blocked_domains: list[str] | None = None,
           freshness: str | None = None, timeout: float = 30.0) -> tuple[int, dict]:
    """打一次搜索。纯文本查询，`type=text2text` 是客户端硬编码的口径。"""
    q = query
    if blocked_domains:
        q += " (" + " ".join(f"-site:{d}" for d in blocked_domains) + ")"
    body: dict = {"query": q, "type": "text2text", "max_results": max_results}
    if allowed_domains:
        body["allowed_domains"] = allowed_domains
    if freshness:
        body["freshness"] = freshness

    req = urllib.request.Request(
        ENDPOINT,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json; charset=utf-8",
            "Accept": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "User-Agent": "CodeBuddy/1.106.1",
            "X-Product": "SaaS",
            "X-Ide-Version": "1.106.1",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", "replace")
        try:
            return exc.code, json.loads(raw)
        except json.JSONDecodeError:
            return exc.code, {"msg": raw[:300]}
    except Exception as exc:  # noqa: BLE001 —— 探针要能区分网络错误与业务错误
        return 0, {"msg": f"{type(exc).__name__}: {exc}"}


def explain(status: int, body: dict) -> str:
    msg = body.get("msg") or json.dumps(body, ensure_ascii=False)[:200]
    hints = {
        401: "token 失效或被拒 —— 去 WorkBuddy 重新登录刷新凭据。",
        403: "权限不足（企业策略 / 该账号无搜索权限）。",
        429: "触发限流（客户端错误码 WebSearchRateLimit=15001），稍后重试。",
        0: "网络层失败，检查代理 / DNS。",
    }
    hint = hints.get(status) or (f"业务错误码 {body.get('code')}" if body.get("code") else None)
    return f"HTTP {status}: {msg}" + (f"\n  ⇒ {hint}" if hint else "")


def cmd_list(items: list[dict]) -> int:
    now = int(time.time())
    print(f"{len(items)} 支 Buddy token")
    for i, it in enumerate(items):
        exp = it["exp"]
        when = datetime.fromtimestamp(exp, tz=timezone.utc).astimezone().strftime("%Y-%m-%d %H:%M") if exp else "-"
        state = "有效" if exp > now else "已过期"
        print(f"  [{i}] {it['nickname']}  sub={it['sub']}  exp={when} ({state})")
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="WorkBuddy 凭据直连 copilot.tencent.com/agenttool/v1/search")
    p.add_argument("query", nargs="?", help="搜索词，2 字符以上")
    p.add_argument("-n", "--max", dest="max_results", type=int, default=5, help="返回条数（默认 5）")
    p.add_argument("--domains", nargs="+", help="只在这些站点内搜（allowed_domains）")
    p.add_argument("--exclude", nargs="+", help="排除这些站点（拼成 -site: 语法）")
    p.add_argument("--freshness", help="时效档位，原样透传给后端")
    p.add_argument("--token", help="显式指定 Bearer token")
    p.add_argument("--cred", default=str(DEFAULT_CRED), help="JetHub credentials.yaml 路径")
    p.add_argument("--list-accounts", action="store_true", help="只列可用账号，不发请求")
    p.add_argument("--json", action="store_true", help="原样输出后端 JSON")
    args = p.parse_args(argv)

    items = collect_tokens(Path(args.cred))
    if args.list_accounts:
        return cmd_list(items)
    if not args.query:
        p.error("需要 query（或用 --list-accounts）")

    picked = pick_token(items, args.token)
    t0 = time.time()
    status, body = search(
        args.query, picked["token"], args.max_results,
        args.domains, args.exclude, args.freshness,
    )
    ms = int((time.time() - t0) * 1000)
    if status != 200 or body.get("code"):
        print(explain(status, body))
        return 1

    if args.json:
        print(json.dumps(body, ensure_ascii=False, indent=2))
        return 0
    results = body.get("results") or []
    print(f"{len(results)} 条 · provider={body.get('provider')} · {ms}ms · 账号={picked['nickname']}")
    for i, item in enumerate(results, 1):
        print(f"\n[{i}] {item.get('title')}")
        print(f"    {item.get('url')}")
        if item.get("site"):
            print(f"    site={item['site']}")
        print(f"    {(item.get('snippet') or '')[:300]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
