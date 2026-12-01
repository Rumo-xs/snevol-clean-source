"""厂商直连适配器注册表。

一个厂商一个 adapter，id 对应 provider 声明里的 `quirks.vendor`。
要加一家：写 `<vendor>.py` 实现 `VendorAdapter`，在下面注册，再在
`engine/providers/` 里声明一家 `protocol: "vendor"` 的厂商即可。

`unsupported.BLOCKED` 里是"确认直连不了"的厂商（附证据），
`blocked()` 给设置页展示原因用 —— 让"为什么这家不能直连"有处可查。
"""

from __future__ import annotations

from .base import VendorAdapter, VendorError, classify
from .codebuddy import CodeBuddyAdapter
from .opencode import OpenCodeAdapter
from .trae import TraeAdapter
from .unsupported import all_blocked, blocked

# buddy / workbuddy 协议相同、凭据域名不同，所以同一个类出两个实例
ADAPTERS: dict[str, VendorAdapter] = {
    "codebuddy": CodeBuddyAdapter(channel="buddy"),
    "workbuddy": CodeBuddyAdapter(channel="workbuddy"),
    "opencode": OpenCodeAdapter(),
    "trae": TraeAdapter(),
}


def get(vendor: str) -> VendorAdapter:
    adapter = ADAPTERS.get(vendor)
    if adapter is None:
        why = blocked(vendor)
        if why is not None:
            raise VendorError(f"{vendor} 不支持直连：{why['reason']}（{why['detail'][:80]}…）",
                              kind="unsupported")
        raise VendorError(f"未注册的厂商适配器：{vendor}", kind="bad_config")
    return adapter


def available() -> list[str]:
    return sorted(ADAPTERS)


__all__ = [
    "ADAPTERS", "VendorAdapter", "VendorError", "all_blocked", "available",
    "blocked", "classify", "get",
]
