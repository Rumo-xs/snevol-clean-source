"""绕开 JetHub 网关，直接用 Buddy 账号凭据打 WorkBuddy 自己的 chat 接口。

为的是回答一个问题：**思考强度档位到底生不生效**。

jethub 是二次转发（`engine_dart/lib/src/llm.dart` → jethub RPC → copilot），
中间那一跳可能把 `reasoning_effort` 吃掉了。这个脚本直接打
`https://copilot.tencent.com/v2/chat/completions`，客户端怎么发就怎么发。

判据不看字数估算，只看三样硬东西：
  - `usage.completion_tokens_details.reasoning_tokens`（后端自己报的思考 token）
  - `reasoning_content` 的实际字符数
  - 首字延迟（流式）

用法：
    python scripts/wb_chat_probe.py --ping                 # 探模型名与鉴权
    python scripts/wb_chat_probe.py --effort off           # 单档
    python scripts/wb_chat_probe.py --sweep                # off/low/high/max 全跑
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
from pathlib import Path

HOST = "https://copilot.tencent.com"
PATH = "/v2/chat/completions"
DEFAULT_CRED = Path(r"<HARNESS_ROOT>/1/jethub/data/config/key/credentials.yaml")
JWT_RE = re.compile(r"eyJ[A-Za-z0-9_\-]{20,}\.[A-Za-z0-9_\-]{20,}\.[A-Za-z0-9_\-]{10,}")

HEADERS = {
    "Content-Type": "application/json; charset=utf-8",
    "Accept": "application/json",
    "X-Requested-With": "XMLHttpRequest",
    "User-Agent": "CodeBuddy/1.106.1",
    "X-Product": "SaaS",
    "X-Ide-Version": "1.106.1",
}


def decode_payload(token: str) -> dict:
    part = token.split(".")[1]
    part += "=" * (-len(part) % 4)
    try:
        return json.loads(base64.urlsafe_b64decode(part))
    except Exception:
        return {}


def tokens_from(cred: Path) -> list[dict]:
    text = cred.read_text(encoding="utf-8", errors="replace")
    seen, out = set(), []
    for tok in JWT_RE.findall(text):
        if tok in seen:
            continue
        seen.add(tok)
        pl = decode_payload(tok)
        if "codebuddy.cn" not in str(pl.get("iss") or ""):
            continue
        out.append({"nick": pl.get("nickname") or "?", "exp": int(pl.get("exp") or 0), "token": tok})
    out.sort(key=lambda x: -x["exp"])
    return out


def post(token: str, body: dict, timeout: float = 180.0) -> tuple[int, dict]:
    req = urllib.request.Request(
        HOST + PATH,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={**HEADERS, "Authorization": f"Bearer {token}"},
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
            return exc.code, {"msg": raw[:400]}
    except Exception as exc:  # noqa: BLE001 —— 探针要能区分网络错误与业务错误
        return 0, {"msg": f"{type(exc).__name__}: {exc}"}


def brief_err(status: int, body: dict) -> str:
    msg = body.get("msg") or body.get("message") or json.dumps(body, ensure_ascii=False)[:300]
    code = body.get("code")
    return f"HTTP {status}" + (f" code={code}" if code else "") + f": {msg}"


def chat(token: str, model: str, prompt: str, effort: str | None,
         max_tokens: int, system: str) -> dict:
    """一次性调用。**必须流式** —— 非流式被后端直接拒：
    `HTTP 400 code=11101 Non-stream chat request is currently not supported`。

    流式还有个好处：能拿到「第一个思考字」和「第一个正文字」分别在第几秒，
    这正是"档位有没有生效"最直观的证据 —— 思考档位低的，应该更晚才开始想、
    或者根本不进入思考。
    """
    body: dict = {
        "model": model,
        "messages": [
            *([{"role": "system", "content": system}] if system else []),
            {"role": "user", "content": prompt},
        ],
        "max_tokens": max_tokens,
        "temperature": 0.7,
        "stream": True,
    }
    if effort:
        body["reasoning_effort"] = effort

    req = urllib.request.Request(
        HOST + PATH,
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={**HEADERS, "Accept": "text/event-stream",
                 "Authorization": f"Bearer {token}"},
        method="POST",
    )
    t0 = time.time()
    content: list[str] = []
    reasoning: list[str] = []
    t_content = t_reason = -1.0
    usage: dict = {}
    finish = ""
    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace").strip()
                if not line or line.startswith(":"):
                    continue
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                try:
                    obj = json.loads(data)
                except json.JSONDecodeError:
                    continue
                if obj.get("usage"):
                    usage = obj["usage"]
                for ch in obj.get("choices") or []:
                    if ch.get("finish_reason"):
                        finish = ch["finish_reason"]
                    d = ch.get("delta") or {}
                    if d.get("reasoning_content"):
                        if t_reason < 0:
                            t_reason = time.time() - t0
                        reasoning.append(d["reasoning_content"])
                    if d.get("content"):
                        if t_content < 0:
                            t_content = time.time() - t0
                        content.append(d["content"])
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", "replace")
        try:
            return {"ok": False, "ms": int((time.time() - t0) * 1000),
                    "err": brief_err(exc.code, json.loads(raw))}
        except json.JSONDecodeError:
            return {"ok": False, "ms": int((time.time() - t0) * 1000),
                    "err": f"HTTP {exc.code}: {raw[:300]}"}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "ms": int((time.time() - t0) * 1000),
                "err": f"{type(exc).__name__}: {exc}"}

    det = usage.get("completion_tokens_details") or {}
    return {
        "ok": True,
        "ms": int((time.time() - t0) * 1000),
        "content_chars": sum(len(x) for x in content),
        "reasoning_chars": sum(len(x) for x in reasoning),
        "reasoning_tokens": det.get("reasoning_tokens"),
        "completion_tokens": usage.get("completion_tokens"),
        "prompt_tokens": usage.get("prompt_tokens"),
        "finish": finish,
        "t_reason": t_reason,
        "t_content": t_content,
        "head": "".join(content)[:60].replace("\n", " "),
        "reason_head": "".join(reasoning)[:80].replace("\n", " "),
    }


PING_PROMPT = "只回四个字：收到了。"
PING_SYSTEM = "你是测试用助手，回答尽量短。"

MODEL_CANDIDATES = [
    "deepseek-v4.1-flash",
    "buddy/deepseek-v4.1-flash",
    "DeepSeek-V4.1-Flash",
    "deepseek-v4-flash",
]


def cmd_ping(tok: str) -> int:
    print(f"账号 {tok[:12]}…  host={HOST}{PATH}\n")
    for m in MODEL_CANDIDATES:
        r = chat(tok, m, PING_PROMPT, None, 32, PING_SYSTEM)
        if r["ok"]:
            print(f"✓ {m:28s} {r['ms']}ms  正文={r['content_chars']}字 "
                  f"思维链={r['reasoning_chars']}字 rtok={r['reasoning_tokens']} "
                  f"finish={r['finish']}")
            print(f"  首思考 {r['t_reason']:.1f}s / 首正文 {r['t_content']:.1f}s")
            print(f"  正文: {r['head']}")
            print(f"  ⇒ 用这个模型名\n")
        else:
            print(f"✗ {m:32s} {r['err'][:160]}")
    return 0


def cmd_one(tok: str, model: str, effort: str | None, prompt: str,
            max_tokens: int, system: str) -> int:
    r = chat(tok, model, prompt, effort, max_tokens, system)
    tag = effort or "(不传)"
    if not r["ok"]:
        print(f"{tag:10s} 失败  {r['err'][:200]}")
        return 1
    print(f"{tag:10s} {r['ms']:>6}ms  正文 {r['content_chars']:>5}字  "
          f"思维链 {r['reasoning_chars']:>6}字  rtok={r['reasoning_tokens']}  "
          f"首思考{r['t_reason']:>5.1f}s 首正文{r['t_content']:>5.1f}s  finish={r['finish']}")
    if r["reason_head"]:
        print(f"           思考开头: {r['reason_head']}")
    return 0


def cmd_sweep(tok: str, model: str, prompt: str, max_tokens: int, system: str) -> int:
    print(f"模型 {model}   prompt={len(prompt)}字  max_tokens={max_tokens}\n")
    rows = []
    for e in [None, "off", "minimal", "low", "medium", "high", "max"]:
        r = chat(tok, model, prompt, e, max_tokens, system)
        tag = e or "(不传)"
        if not r["ok"]:
            print(f"{tag:10s} 失败  {r['err'][:180]}")
            rows.append((tag, None))
            continue
        print(f"{tag:10s} {r['ms']:>6}ms  正文 {r['content_chars']:>5}字  "
              f"思维链 {r['reasoning_chars']:>6}字  rtok={str(r['reasoning_tokens']):>5s}  "
              f"首思考{r['t_reason']:>5.1f}s 首正文{r['t_content']:>5.1f}s")
        rows.append((tag, r))
    ok = [(t, r) for t, r in rows if r]
    if len(ok) >= 2:
        cs = [r["reasoning_chars"] for _, r in ok]
        print(f"\n思维链区间 {min(cs)}–{max(cs)} 字（比值 {max(cs)/max(1,min(cs)):.1f}x）")
        if max(cs) / max(1, min(cs)) < 1.5:
            print("⇒ 各档差异小于 1.5 倍：**档位实际上不生效**（或波动盖过了效果）")
        else:
            print("⇒ 各档有明显差异：档位生效")
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="直连 copilot.tencent.com/v2/chat/completions 测思考档位")
    p.add_argument("--cred", default=str(DEFAULT_CRED))
    p.add_argument("--token")
    p.add_argument("--model", default="deepseek-v4.1-flash")
    p.add_argument("--effort", help="off/minimal/low/medium/high/xhigh/max")
    p.add_argument("--ping", action="store_true", help="探模型名与鉴权")
    p.add_argument("--sweep", action="store_true", help="所有档位跑一遍")
    p.add_argument("--prompt", default="", help="用户消息")
    p.add_argument("--system", default="", help="系统提示")
    p.add_argument("--max-tokens", type=int, default=600)
    p.add_argument("--prompt-file", help="从文件读用户消息（测长文用）")
    args = p.parse_args(argv)

    items = tokens_from(Path(args.cred))
    if not items:
        print("凭据库里没有 Buddy token")
        return 2
    tok = args.token or items[0]["token"]
    now = int(time.time())
    alive = [x for x in items if x["exp"] > now]
    print(f"凭据 {len(items)} 支，有效 {len(alive)} 支，用 [{items[0]['nick']}]"
          f"{'' if alive else '（已全部过期）'}\n")

    prompt = args.prompt
    if args.prompt_file:
        prompt = Path(args.prompt_file).read_text(encoding="utf-8", errors="replace")
    if not prompt:
        prompt = PING_PROMPT

    if args.ping:
        return cmd_ping(tok)
    if args.sweep:
        return cmd_sweep(tok, args.model, prompt, args.max_tokens, args.system)
    return cmd_one(tok, args.model, args.effort, prompt, args.max_tokens, args.system)


if __name__ == "__main__":
    raise SystemExit(main())
