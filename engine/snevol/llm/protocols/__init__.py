"""协议适配器集合。router 通过名字查找，新增协议在此登记。"""

from . import anthropic, gemini, openai_compat, vendor

__all__ = ["anthropic", "gemini", "openai_compat", "vendor"]
