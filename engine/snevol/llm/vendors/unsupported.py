"""明确"直连不了"的厂商，连同原因。

写这个不是为了凑数：模块里留一张"谁不能直连、为什么"的表，
下次有人问"qoder 怎么不直连"时，不用再去翻 bundle 找证据。

依据都来自宿主 bundle（`<HARNESS_ROOT>/1/jethub/build/main.cjs`）里的注释，
它们是维护者实测后写下的，不是我的推断。
"""

from __future__ import annotations

BLOCKED: dict[str, dict[str, str]] = {
    "qoder": {
        "label": "Qoder（中国版）",
        "reason": "CN 没有公开的 OpenAI 兼容端点",
        "detail": (
            "bundle 第 55991–55998 行实测注释："
            "`gateway.qoder.com.cn/model/v1/chat/completions` 与 "
            "`openapi.qoder.com.cn/model/v1/chat/completions` 都回 503（alb 无上游路由）；"
            "现役调用走 `encryptedInferBase`（gateway.qoder.com.cn）的**加密推理**，"
            "请求体需要先按它的方案加密。要接必须先复现这套加密，属于逆向工作，"
            "不是加一个适配器能解决的。"
        ),
        "workaround": "继续走 JetHub 网关（它已经实现了加密这一段）。",
    },
    "codearts": {
        "label": "CodeArts（华为云）",
        "reason": "走华为云 STS 临时令牌 + 专有 portal 接口",
        "detail": (
            "凭据是 `access_key_id` + `secret_access_key` + `security_token` 三元组，"
            "有效期 3 小时，需要 STS 换发；接口是 `codearts.huaweicloud.com` 的 portal 协议，"
            "不是 OpenAI 形状。换发本身可做，但换发完仍要按华为云签名规范签名每个请求。"
        ),
        "workaround": "继续走 JetHub 网关（它负责 STS 换发）。令牌过期时那批模型会报 STS5.1806。",
    },
}


def blocked(vendor: str) -> dict[str, str] | None:
    return BLOCKED.get(vendor)


def all_blocked() -> dict[str, dict[str, str]]:
    return dict(BLOCKED)
