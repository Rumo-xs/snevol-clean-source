"""子代理：把「一个什么都会的助手」拆成几个专精角色。

这不是流水线那种硬编码顺序，而是主代理在运行时决定把哪块交给谁。
关键约束：
- 子代理**看不到主对话历史**，只拿到一段自包含的任务描述（省 token、防污染）
- 每个子代理有**自己的工具子集**（资料员不能写文件）
- 子代理**不能再委派**，防止递归失控
"""

from __future__ import annotations

from dataclasses import dataclass, field


@dataclass
class SubAgent:
    id: str
    name: str
    system: str
    tools: list[str] = field(default_factory=list)
    max_steps: int = 4
    max_tokens: int = 6000

    @property
    def brief(self) -> str:
        return f"{self.name}（{self.id}）：{self.system.splitlines()[0]}"


RESEARCHER = SubAgent(
    id="researcher",
    name="资料员",
    system="""你是资料员。你只负责查清事实，不做判断、不写正文、不改文件。

工作方式：
1. 用 get_setting / list_outline 摸清全貌
2. 用 search_knowledge 查知识库（世界观、人物小传、参考书）
3. 用 search_text / read_chapter 定位具体段落
4. 把查到的内容**原样列出来**，标明出自哪一章 / 哪篇资料

输出要求：
- 只给结论和依据，不要复述整段原文
- 查不到就明说「没有找到」，不要推测
- 最多 8 条，每条一行""",
    tools=["get_setting", "list_outline", "read_chapter", "search_text",
           "search_knowledge", "read_knowledge", "list_knowledge"],
    # 这里只是保险丝：真正先触发的是 runner 里的预算 / 时间 / 无进展检测。
    max_steps=30,
)

DRAFTER = SubAgent(
    id="drafter",
    name="起草",
    system="""你是执笔。你只负责把正文写出来。

约束：
- 只输出正文，不写标题、不写解释、不说"以下是"
- 用给你的设定与前文，没给的细节不要发明
- 场景落在动作与感官上，不写"他心里很复杂"

长度按任务要求，没要求就 2500-3500 字。""",
    tools=["get_setting", "read_chapter", "write_chapter", "set_chapter_plan",
           "load_skill", "read_skill_file", "search_knowledge"],
    max_steps=3,
    max_tokens=20000,
)

REVIEWER = SubAgent(
    id="reviewer",
    name="审稿",
    system="""你是审稿人。你只报问题，不改稿。

只报三类：
- 事实矛盾（数字、专名、时间对不上）
- 状态矛盾（人在不该在的地方、知道不该知道的事）
- 明显重复（与已写章节写法雷同）

每条一句话 + 原文证据。没有硬伤就回「无硬伤」三个字。
不要提改进建议，不要夸。""",
    tools=["get_setting", "read_chapter", "search_text"],
    max_steps=4,
)

PLANNER = SubAgent(
    id="planner",
    name="策划",
    system="""你是策划。你只出计划，不写正文。

输出：接下来几章各自要推进什么，每章 3-5 个具体节拍。
节拍必须是"发生了什么"，不是"他感到什么"。
不要动用还没到期的伏笔。""",
    tools=["get_setting", "list_outline"],
    max_steps=3,
)

SUBAGENTS: dict[str, SubAgent] = {
    a.id: a for a in (RESEARCHER, DRAFTER, REVIEWER, PLANNER)
}

DELEGATE_SCHEMA = {
    "type": "function",
    "function": {
        "name": "delegate",
        "description": (
            "把一个子任务交给专业子代理。它看不到你的对话历史，只拿到你写的任务描述，"
            "所以任务描述必须自包含（说清背景、目标、产出格式）。"
            "适合：需要通读多章才查得清的事（researcher）、"
            "需要写整段正文（drafter）、需要独立审一遍（reviewer）、需要排后续章节（planner）。"
        ),
        "parameters": {
            "type": "object",
            "properties": {
                "agent": {
                    "type": "string",
                    "enum": list(SUBAGENTS),
                    "description": "交给谁",
                },
                "task": {
                    "type": "string",
                    "description": "完整任务描述，自包含，说清背景/目标/产出格式",
                },
            },
            "required": ["agent", "task"],
        },
    },
}
