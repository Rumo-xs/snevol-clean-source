"""生成 jethub 业务清单的逐模块附录，替换 docs/jethub-business-map.md 里的占位符。

用途：保证 164 个模块一个不漏地被归类，并暴露未归类的残留。
"""
from __future__ import annotations

import pathlib
import sys

SRC = pathlib.Path(r"E:\harness\1\src")
DOC = pathlib.Path(r"<APP_ROOT>\docs\jethub-business-map.md")
PLACEHOLDER = "<!--MODULE_INDEX-->"

DOMAINS: dict[str, tuple[str, set[str]]] = {
    "渠道接入": (
        "A",
        {
            "codearts-credits", "sign",
            "buddy", "buddy-adapter", "buddy-auth", "buddy-oauth", "buddy-growth",
            "buddy-balance-rank", "buddy-balance-selector",
            "trae", "trae-adapter", "trae-auth", "trae-oauth", "trae-credits",
            "trae-cooldown-table", "trae-errors", "trae-product",
            "zcode", "zcode-adapter", "zcode-anthropic", "zcode-auth", "zcode-captcha",
            "zcode-carrier-page", "zcode-diagnostics", "zcode-identity", "zcode-login",
            "zcode-product", "zcode-transport", "zcode-upstream",
            "cline", "cline-adapter", "cline-auth", "cline-credits", "cline-models",
            "cline-models-dev", "cline-oauth", "cline-product", "cline-quota",
            "cline-rate-limit", "cline-request-log", "cline-routing",
            "gemini", "gemini-adapter", "gemini-auth", "gemini-credits", "gemini-messages",
            "gemini-oauth", "gemini-project", "gemini-sigstore",
            "loomy", "loomy-adapter", "loomy-auth", "loomy-balance-rank",
            "loomy-balance-selector", "loomy-credits", "loomy-oauth", "loomy-onboarding",
            "loomy-product", "loomy-sign", "loomy-wechat", "loomy-wechat-login",
            "lobsterai", "lobsterai-adapter", "lobsterai-auth", "lobsterai-credits",
            "lobsterai-errors", "lobsterai-oauth", "lobsterai-product",
            "minimax", "minimax-adapter", "minimax-auth", "minimax-credits",
            "minimax-messages", "minimax-oauth", "minimax-product",
            "qoder", "qoder-adapter", "qoder-auth", "qoder-credits", "qoder-envelope",
            "qoder-machine", "qoder-oauth", "qoder-product", "qoder-wasm",
            "raccoon", "raccoon-adapter", "raccoon-auth", "raccoon-credits",
            "raccoon-login-page", "raccoon-oauth", "raccoon-product", "raccoon-qr",
            "opencode", "opencode-adapter", "opencode-auth", "opencode-capability",
            "opencode-messages", "opencode-product", "opencode-proxy", "opencode-rpc",
        },
    ),
    "凭据与账号": (
        "B",
        {
            "login", "oauth", "credential-resolver", "account-pool", "account-probe",
            "token-ledger", "token-ledger-store", "permanent-lock-store", "refresh",
            "refresh-scheduler", "expiry-sync", "provider-expiry", "provider-onboarding",
            "settings-compat",
        },
    ),
    "积分·签到·用量": ("C", {"credits", "provider-credits", "auto-checkin", "usage-badge",
                              "badge-preferences", "badge-subscription", "auto-badge"}),
    "登录载体与反风控": ("D", {"captcha-backoff", "captcha-carrier", "captcha-carrier-server",
                               "captcha-pool", "captcha-requirement", "captcha-supply",
                               "chromium-session", "session-title"}),
    "模型目录与路由": ("E", {"models", "model-catalog", "canonical-models", "aggregate-catalog",
                             "model-gate", "model-queue", "serial-queue", "dead-model-store",
                             "catalog-broadcast", "catalog-prewarm", "remote-catalog-gate",
                             "reasoning-ladder", "zero-output-guard", "loop-recovery",
                             "retry-after", "ttl-cache"}),
    "协议与网关": ("F", {"llm-adapter", "llm-register-compat", "openai-compat", "sse",
                         "message-shape", "auto-adapter", "aggregate-adapter",
                         "aggregate-core", "aggregate-expiry", "image-budget"}),
    "服务与存储": ("G", {"index", "service", "product", "provider-registry",
                         "provider-runtime", "jet-hub-rpc", "jet-hub-store", "backup", "types"}),
}


def main() -> int:
    files = {p.stem: len(p.read_text(encoding="utf-8").splitlines()) for p in SRC.glob("*.ts")}
    owner: dict[str, str] = {}
    for name, (_, members) in DOMAINS.items():
        for mod in members:
            if mod in owner:
                print(f"[!] 模块被重复归类：{mod}（{owner[mod]} / {name}）", file=sys.stderr)
            owner[mod] = name

    missing_src = [m for m in owner if m not in files]
    unclassified = [m for m in files if m not in owner]

    lines: list[str] = []
    total_mods = 0
    total_lines = 0
    for name, (code, _) in DOMAINS.items():
        mods = sorted((m for m, d in owner.items() if d == name), key=lambda x: (-files.get(x, 0), x))
        sub = sum(files.get(m, 0) for m in mods)
        total_mods += len(mods)
        total_lines += sub
        lines.append(f"### {code}. {name}（{len(mods)} 个模块 / {sub:,} 行）\n")
        lines.append("| 模块 | 行数 |")
        lines.append("|---|---|")
        for m in mods:
            lines.append(f"| `{m}` | {files.get(m, 0)} |")
        lines.append("")

    if unclassified:
        lines.append(f"### 未归类残留（{len(unclassified)}）\n")
        lines.append("| 模块 | 行数 |")
        lines.append("|---|---|")
        for m in sorted(unclassified, key=lambda x: -files[x]):
            lines.append(f"| `{m}` | {files[m]} |")
        lines.append("")

    lines.append(f"**合计：{total_mods} 个已归类模块 / {total_lines:,} 行**")
    if unclassified:
        lines.append(f" + {len(unclassified)} 个未归类 / {sum(files[m] for m in unclassified):,} 行")
    lines.append(f"；源目录实测 {len(files)} 个文件 / {sum(files.values()):,} 行。")
    if missing_src:
        lines.append(f"\n> ⚠ 清单里这些模块在源码中找不到：{', '.join(sorted(missing_src))}")

    doc = DOC.read_text(encoding="utf-8")
    if PLACEHOLDER not in doc:
        print("占位符不存在，未写入", file=sys.stderr)
        return 1
    DOC.write_text(doc.replace(PLACEHOLDER, "\n".join(lines)), encoding="utf-8")

    print(f"已归类 {total_mods} 个 / {total_lines:,} 行；未归类 {len(unclassified)}；源码 {len(files)} 个 / {sum(files.values()):,} 行")
    if unclassified:
        print("未归类：", ", ".join(sorted(unclassified)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
