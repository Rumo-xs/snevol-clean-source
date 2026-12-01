"""技能包的元信息。"""

from __future__ import annotations

from pydantic import BaseModel, Field


class SkillMeta(BaseModel):
    slug: str
    name: str
    description: str = ""
    when_to_use: str = ""
    version: str = ""
    license: str = ""
    enabled: bool = True
    auto_load: bool = False      # 写正文时自动把 SKILL.md 正文注入 system
    files: int = 0
    chars: int = 0               # SKILL.md 正文长度
    installed_at: float = 0.0
    updated_at: float = 0.0
    source: str = ""             # 原始路径或 zip
    builtin: bool = False        # 随项目预装的题材规范（"固有知识库"里的那十套）
    hash: str = ""
    warnings: list[str] = Field(default_factory=list)

    @property
    def brief(self) -> str:
        return self.description.split("\n")[0][:160]


class SkillManifest(BaseModel):
    version: int = 1
    skills: list[SkillMeta] = Field(default_factory=list)
