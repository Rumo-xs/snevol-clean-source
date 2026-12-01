#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""从 OpenCode Go 的 /v1/models 生成 Snevol 厂商预设。

为什么要有这个脚本，而不是手写 JSON：
  - Go 模型目录变动频繁（本次快照 32 个，历史上 38 个，还有来有走）。
    手写一份就等于埋一份会过期的文档，而且上下文/输出长度必错。
  - `/models` 端点**免认证**即可读（实测 200），所以任何人任何时候
    都能一条命令重新生成，不需要密钥、不会有凭据泄漏到仓库。

用法：
    python scripts/gen_opencode_provider.py            # 用线上最新数据
    python scripts/gen_opencode_provider.py --check    # 只比对差异，不写文件

产出（两份内容一致，一份给桌面引擎、一份给手机端 assets）：
    engine/providers/opencode.json
    app/assets/providers/opencode.json
"""

from __future__ import annotations

import argparse
import json
import sys
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
TARGETS = [
    REPO / "engine" / "providers" / "opencode.json",
    REPO / "app" / "assets" / "providers" / "opencode.json",
]
MODELS_URL = "https://opencode.ai/inference/go/v1/models"

PROVIDER_ID = "opencode"
LABEL = "OpenCode Go"
BASE_URL = "https://opencode.ai/inference/go/v1"
KEY_REF = "OPENCODE_API_KEY"

# 主观能力分（1-5），路由用 planning / prose / json / long_form 四个维度。
# 这不是从 API 能读出来的东西，只能人判 —— 所以显式列在这里，
# 而不是用"名字里带 glm 就 prose=5"之类的启发式，那种规则一加模型就歪。
QUALITY: dict[str, dict[str, int]] = {
    "deepseek-v4.1-flash":         {"planning": 4, "prose": 4, "json": 4, "long_form": 4},
    "deepseek-v4-pro":             {"planning": 4, "prose": 5, "json": 4, "long_form": 4},
    "glm-5.2":                     {"planning": 4, "prose": 5, "json": 4, "long_form": 4},
    "glm-5.3":                     {"planning": 4, "prose": 5, "json": 5, "long_form": 4},
    "glm-5.3-flash":               {"planning": 3, "prose": 4, "json": 4, "long_form": 4},
    "grok-4.7":                    {"planning": 5, "prose": 3, "json": 4, "long_form": 4},
    "muse-spark-1.2-contributor":  {"planning": 4, "prose": 3, "json": 4, "long_form": 4},
    "muse-spark-1.3-contributor":  {"planning": 4, "prose": 3, "json": 4, "long_form": 4},
    "gpt-5.6-luna":                {"planning": 4, "prose": 4, "json": 4, "long_form": 4},
    "gpt-6-luna":                  {"planning": 5, "prose": 4, "json": 5, "long_form": 4},
    "claude-haiku-5-5":            {"planning": 4, "prose": 5, "json": 5, "long_form": 4},
    "hy3":                         {"planning": 3, "prose": 4, "json": 3, "long_form": 4},
    "hy4":                         {"planning": 4, "prose": 4, "json": 4, "long_form": 4},
    "hy4-preview":                 {"planning": 4, "prose": 4, "json": 4, "long_form": 4},
    "hy4-flash-free":              {"planning": 3, "prose": 4, "json": 3, "long_form": 5},
    "kimi-k2.7-code":              {"planning": 3, "prose": 3, "json": 4, "long_form": 3},
    "kimi-k3":                     {"planning": 5, "prose": 4, "json": 5, "long_form": 5},
    "kimi-k3.1-pro":               {"planning": 5, "prose": 4, "json": 5, "long_form": 5},
    "mimo-v2.6-flash":             {"planning": 3, "prose": 4, "json": 4, "long_form": 4},
    "mimo-v2.6-pro":               {"planning": 4, "prose": 4, "json": 4, "long_form": 4},
    "minimax-m3":                  {"planning": 4, "prose": 4, "json": 4, "long_form": 4},
    "minimax-m3.1-flash":          {"planning": 3, "prose": 4, "json": 4, "long_form": 5},
    "longcat-2.0":                 {"planning": 3, "prose": 4, "json": 4, "long_form": 4},
    "longcat-2.5-free":            {"planning": 3, "prose": 4, "json": 4, "long_form": 5},
    "step-5-preview":              {"planning": 4, "prose": 4, "json": 4, "long_form": 3},
    "beam-free":                   {"planning": 3, "prose": 3, "json": 3, "long_form": 4},
    "iceman-contributor-free":     {"planning": 3, "prose": 3, "json": 3, "long_form": 4},
    "qwen3.7-plus":                {"planning": 3, "prose": 5, "json": 4, "long_form": 4},
    "qwen3.8-flash":               {"planning": 3, "prose": 4, "json": 4, "long_form": 4},
    "qwen3.8-max":                 {"planning": 4, "prose": 5, "json": 4, "long_form": 4},
    "qwen4-max":                   {"planning": 5, "prose": 5, "json": 4, "long_form": 4},
    "gemini-4-argon":              {"planning": 5, "prose": 4, "json": 5, "long_form": 5},
}
DEFAULT_QUALITY = {"planning": 3, "prose": 3, "json": 3, "long_form": 3}


def fetch_models() -> list[dict]:
    req = urllib.request.Request(MODELS_URL, headers={
        "Accept": "application/json",
        "User-Agent": "snevol-provider-gen/1.0",
    })
    with urllib.request.urlopen(req, timeout=30) as resp:
        doc = json.loads(resp.read().decode("utf-8"))
    data = doc.get("data")
    if not isinstance(data, list) or not data:
        raise SystemExit(f"模型列表为空或格式异常：{MODELS_URL}")
    return data


def build_caps(item: dict) -> list[str]:
    """从 API 的能力矩阵推 caps，不靠模型名猜。"""
    caps = ["chat"]
    limit = item.get("limit") or {}
    try:
        ctx_in = int(limit.get("context") or 0)
    except (TypeError, ValueError):
        ctx_in = 0
    if ctx_in >= 200_000:
        caps.append("long_form")

    capabilities = item.get("capabilities") or {}
    if (capabilities.get("tools") or {}).get("supported"):
        caps.append("tools")
    if capabilities.get("structured_output"):
        caps.append("json")
    if (capabilities.get("reasoning") or {}).get("supported"):
        caps.append("reasoning")

    inputs = ((item.get("modalities") or {}).get("input")) or []
    if any(str(m).startswith("image/") for m in inputs):
        caps.append("vision")
    return caps


def build_model(item: dict) -> dict:
    mid = str(item.get("id") or "").strip()
    limit = item.get("limit") or {}
    cost = ((item.get("cost") or {}).get("text") or {})
    price_in = (cost.get("input") or {})
    ctx_in = int(limit.get("context") or 32768)
    ctx_out = int(limit.get("output") or 4096)
    return {
        "id": mid,
        "api_id": mid,
        "label": str(item.get("name") or mid),
        "ctx_in": ctx_in,
        "ctx_out": ctx_out,
        "caps": build_caps(item),
        "price": {
            "input": float(price_in.get("price") or 0.0),
            "output": float((cost.get("output") or {}).get("price") or 0.0),
            # 缓存命中价：Go 的 cost.cache.read 是"读到缓存"的单价
            "cached_input": float((price_in.get("cache") or {}).get("read") or 0.0),
        },
        "quality": dict(QUALITY.get(mid) or DEFAULT_QUALITY),
        "deprecated": False,
    }


def build_provider(items: list[dict]) -> dict:
    models = [build_model(i) for i in items if str(i.get("id") or "").strip()]
    models.sort(key=lambda m: (m["price"]["input"] + m["price"]["output"], m["id"]))
    return {
        "id": PROVIDER_ID,
        "label": LABEL,
        "protocol": "openai",
        "base_url": BASE_URL,
        # key_ref 与其他厂商同构：密钥落在 <运行态>/data/config/key/<REF>.json
        "auth": {"type": "bearer", "key_ref": KEY_REF},
        "models": models,
        "quirks": {
            "max_tokens_field": "max_tokens",
            "stream_usage": True,
            "json_mode": "native",
            # Go 网关对部分模型只接受默认 temperature，统一不发；
            # 主机名 opencode.ai 本来也会自动命中，这里显式写死避免以后换 base_url 踩坑。
            "no_temperature": True,
            "headers": {"x-opencode-session": "snevol-go"},
        },
        "enabled": True,
        "notes": (
            "OpenCode Go 订阅网关（$10/月起）。base_url 必须是 /inference/go/v1 —— "
            "/inference/openai/v1 走的是按量 credits，Go 额度不覆盖，会直接 402。"
            "网关强制要求 x-opencode-session 头（缺了 400 MissingSessionID），"
            "这里用 quirks.headers 固定一个，会话级共享即可。"
            "免费模型（-free / beam-free 等）不需要余额，付费模型按 Go 月额度扣。"
            "gemini-4-argon 等上游有间歇 429，客户端需自带退避重试。"
            "模型清单由 scripts/gen_opencode_provider.py 从 /v1/models 生成，勿手改。"
        ),
    }


def dump(provider: dict) -> str:
    return json.dumps(provider, ensure_ascii=False, indent=2) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="只比对差异，不写文件")
    args = ap.parse_args()

    items = fetch_models()
    provider = build_provider(items)
    text = dump(provider)

    print(f"上游模型数：{len(provider['models'])}")
    free = [m["id"] for m in provider["models"]
            if m["price"]["input"] == 0 and m["price"]["output"] == 0]
    print(f"免费模型：{len(free)} -> {', '.join(free) if free else '(无)'}")

    changed = False
    for target in TARGETS:
        old = target.read_text(encoding="utf-8") if target.exists() else ""
        same = old == text
        state = "一致" if same else ("新增" if not old else "有差异")
        print(f"  {state:<4} {target.relative_to(REPO)}")
        if not same:
            changed = True
            if not args.check:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(text, encoding="utf-8")

    if args.check:
        return 1 if changed else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
