# Snevol 架构

写长篇小说的工作台：Flutter 桌面端 + Python 推理/编排引擎。

---

## 0. 技术选型（结论）

| 层 | 选型 | 判断依据 |
|---|---|---|
| 界面 | **Flutter 3.44.6 / Windows desktop** | 已在本机实测 `flutter build windows` 通过（MSVC BuildTools + Win SDK 10.0.26100 齐备） |
| 引擎 | **Python 3.12.6**，本地 HTTP 服务 | TTS 混音 / EPUB3 / 分章清洗 / ONNX 记忆 / 各家 SDK 全在 Python 侧 |
| 通信 | **HTTP + SSE**，不引入 WebSocket | 单向流式够用；中断用 `POST /runs/{id}/cancel`；可 `curl` 直接调试 |
| 真相源 | **文件系统（Markdown + JSON）** | 正文必须能 git、能 diff、能被别的工具打开 |
| 运行态 | SQLite（索引/任务/用量） | 可删可重建，不进 git |
| 契约 | JSON Schema（`contracts/`） | 前后端与 LLM 三方共用一个真相 |

**为什么不纯 Dart**：TTS 要做样本级 PCM 叠加、`alimiter` 群延迟补偿、F0 实测选角；EPUB3 打包；分章与文本清洗。这些在 Python 侧有现成且已经踩过坑的实现，Dart 侧要从零重写一遍音频栈，不划算。

**代价（必须认）**：双进程 ⇒ 打包体积 +40MB 左右、需要管理子进程生命周期、IPC 出错时定位跨两个进程。缓解：引擎 `--port 0` 自选端口，启动后向 stdout 打一行握手 JSON（`{"port":..,"token":..}`），宿主捕获。**已实现**（`app/lib/core/engine_launcher.dart`）：环境里给了端口就用，否则探测 8787 且要求接口齐全才复用，都没有就用随机端口拉起 `.venv` 里的 Python；退出窗口时 kill 子进程（引擎没有未落盘状态，所有项目写入都是 tmp + 原子替换）。注意 Windows 上 `.venv\Scripts\python.exe` 会再拉一个 base python，进程列表里看到两个是正常的，逻辑上是一个引擎。

---

## 1. 仓库结构

根目录只留 6 项，这是"简洁"的硬指标。

```
Snevol/
├─ app/                 # Flutter 桌面端
│  └─ lib/
│     ├─ core/          # 主题 / 路由 / IPC 客户端 / 全局状态
│     ├─ features/      # 按业务切：library studio blueprint continuity adapt voice providers settings
│     ├─ widgets/       # 跨业务复用组件
│     └─ main.dart
├─ engine/              # Python 引擎
│  ├─ snevol/
│  │  ├─ api/           # HTTP 路由（薄层，只做参数校验与转发）
│  │  ├─ llm/           # 厂商抽象：注册表 / 协议适配 / 路由 / 用量
│  │  ├─ agents/        # 编排：图 / 节点 / 上下文装配 / 检查点
│  │  ├─ project/       # 项目文件模型（读写 + schema 校验）
│  │  ├─ continuity/    # 确定性一致性校验器
│  │  ├─ audio/         # 剧本解析 / 选角 / TTS / 混音
│  │  └─ store/         # SQLite 索引与任务表
│  ├─ providers/        # ★ 声明式厂商注册表，一个厂商一个 JSON
│  ├─ prompts/zh/       # ★ prompt 外置，热加载，槽位 sys.* / usr.* / frag.*
│  ├─ contracts/        # 与 ../contracts 同步的 schema 副本（打包用）
│  └─ pyproject.toml
├─ contracts/           # JSON Schema：唯一真相，前后端共同引用
├─ docs/                # 架构与决策记录
└─ scripts/             # 启动 / 打包 / 自检
```

**分层铁律**

- `api/` 不写业务。路由只做：解析 → 调 service → 序列化。
- `agents/` 不直连厂商 SDK，只调 `llm/`。换模型不改 agent。
- `project/` 不依赖 `agents/`。文件格式是底层，不能被上层污染。
- 单文件 ≤300 行（与既有工程规范一致）。

---

## 2. LLM 厂商管理器

**目标：新增一家厂商 = 加一个 JSON 文件，不改 UI、不改 agent。**

三层，职责严格分离：

```
providers/*.json  ──►  registry  ──►  protocol adapter  ──►  统一事件流
（纯数据）            （加载+校验）      （只有 4 个）         （delta/usage/done/error）
```

### 2.1 声明式描述

```json
{
  "id": "deepseek",
  "label": "DeepSeek",
  "protocol": "openai",
  "base_url": "https://api.deepseek.com/v1",
  "auth": { "type": "bearer", "key_ref": "DEEPSEEK_API_KEY" },
  "models": [
    {
      "id": "deepseek-chat",
      "label": "V3.2 通用",
      "ctx_in": 65536,
      "ctx_out": 8192,
      "caps": ["chat", "json", "tools", "long_form"],
      "price": { "in": 2.0, "out": 8.0, "unit": "1M" },
      "quality": { "prose": 4, "planning": 4, "json": 4 }
    }
  ],
  "quirks": { "stream_usage": true, "json_mode": "native" }
}
```

- `caps` 决定**它能被派什么活**：写正文要 `long_form`，出 JSON 要 `json`，做规划要 `planning`。
- `quality` 是 0–5 的主观分，路由时用 `caps 命中 × quality / 成本` 排序，不写死"哪个模型最好"。
- `quirks` 收敛所有脏差异，见下。

### 2.2 只有 4 个协议适配器

`openai`（含所有兼容层）/ `anthropic` / `gemini` / `custom`。

四种协议各写一个 `stream()`，产出同一种事件：

```python
{"type":"delta",  "text":"他推开门"}
{"type":"usage",  "in":1024, "out":300, "cached":0}
{"type":"done",   "finish":"stop"}
{"type":"error",  "code":"rate_limit", "retry_after":3}
```

### 2.3 quirks：真实世界的脏差异

不处理这些，接第二家就会炸：

| 差异 | 表现 | 收敛方式 |
|---|---|---|
| 输出长度字段 | OpenAI 新模型要 `max_completion_tokens`，其余要 `max_tokens` | `quirks.max_tokens_field` |
| 温度限制 | 部分推理模型只接受 `temperature=1` | `quirks.no_temperature` |
| 流式用量 | 不开 `stream_options.include_usage` 就没有 token 数，成本算不出来 | `quirks.stream_usage` |
| system 位置 | Anthropic 是顶层字段，OpenAI 是 messages[0] | 协议层吸收 |
| JSON 模式 | `json_object` / `response_schema` / 只能靠提示词 | `quirks.json_mode` |

**JSON 输出一律不可信**：即便声明了 JSON 模式，也走 `解析 → schema 校验 → 失败带错误信息重试 1 次 → 仍失败则抛结构化异常并打 flag`。禁止静默接受。

### 2.4 路由与降级

一次调用声明需求，不指定具体模型：

```python
llm.complete(task="chapter.draft", caps=["long_form"], tokens_hint=6000, json=False)
```

路由顺序：`caps 全命中` → 按 `quality/成本` 排序 → 取 top1；失败按序降级，**降级必须记录到用量表**，否则成本分析会失真。

---

## 3. Agent 编排

### 3.1 核心判断：不做自由对话式多 agent

AutoGen / CrewAI 那种"多个 agent 互相聊天"，在长篇写作上必然烂尾：上下文指数膨胀、责任无法归属、失败无法断点续跑。

**采用：有向无环图 + 强类型产物 + 检查点。**

节点之间的箭头流动的是 **JSON，不是自然语言**。

```
Blueprint ──► VolumePlan ──► ChapterPlan ──► ScenePlan ──► Draft ──► Review ──► Commit
   总策划        构思           构思           构思          写作       审阅       校验
```

### 3.2 五个 LLM 角色 + 一个确定性校验器

| 用户叫法 | 节点 | LLM? | 输入 | 产物 | 失败重试 |
|---|---|---|---|---|---|
| 总策划 | `Director` | ✅ | premise + 目标篇幅 + 关系轴 | `blueprint.json` | 人工确认，自动重试 1 次 |
| 构思 | `Architect` | ✅ | blueprint + 已完成章节摘要 | `chapter.plan.json` | 自动 2 次 |
| 灵感 | `Muse` | ✅ **按需** | 卡点描述 + 母题库检索 | `beats.json`（N 候选） | 不作为流水线节点，被 Writer 当工具调 |
| 写作 | `Writer` | ✅ | scene plan + 上下文包 | `draft.md` | 自动 1 次（换模型） |
| 审阅 | `Critic` | ✅ | draft + 评分维度 | `review.json`（分数+行内建议） | 不打回重写，只标注 |
| 一致性 | `Continuity` | ❌ **确定性** | draft + 世界状态 | `violations.json` | 无（纯计算） |

**Continuity 为什么必须是确定性代码**：让 LLM 检查一致性，会漏、会编、会自相矛盾。改成四条可计算规则：

1. **专名表**：`entities.json` 里没有的人名/地名/功法名出现在正文 → 红旗（正则 + 编辑距离近似）
2. **状态前置条件**：角色状态用 JSON Patch 增量维护（`alive/dead`、`location`、`injuries`、`knows[]`），动作声明 `requires`，不满足即违规
3. **伏笔账本**：埋设/回收成对记账，`overdue > N 章` 告警
4. **时间线单调**：章内时间戳不得回退

这四条能拦住 80% 的真实翻车，且零 token 成本、可复现。

### 3.3 并发：批次并行 + 写时隔离

相邻章节共享世界状态，**不能简单并行**。

```
批次 = 一组"无共享可变状态"的章节（不同 POV / 不同地点 / 无交叉角色）
批次内：并行
批次间：串行，提交世界状态
```

世界状态带版本号：节点启动拿 snapshot，提交时 3-way merge，冲突则该章降级为串行重跑。宁可慢，不可错。

### 3.4 上下文预算

Writer 需要什么、不需要什么，必须写死，否则一定爆。

| 层 | 内容 | 预算 |
|---|---|---|
| L0 | 全书 premise + 主线摘要 | 600 字 |
| L1 | 本卷摘要 | 400 字 |
| L2 | 前 3 章滚动摘要（每章 150 字） | 450 字 |
| L3 | 上一章结尾原文 | 800 字 |
| L4 | 本章 plan + 在场角色卡 + 风格指纹 + 待回收伏笔 | 动态 |

**不做全书向量检索喂给 Writer**：纯语义相似度对小说无用（会把 30 章前的同场景拉进来，破坏时间连续性）。要检索时按 `在场角色 ∩ 地点 ∩ 时间窗` 做硬过滤，再做相似度排序。

---

## 4. 业务分块

| 块 | 职责 | 主要界面 |
|---|---|---|
| **Library** 书库 | 项目列表、新建、导入 TXT/EPUB、元信息 | 卡片网格 |
| **Blueprint** 蓝图 | 世界观、人物卡、关系轴、结构骨架、母题、伏笔总账 | 表单 + 关系图 |
| **Studio** 写作台 | 章节树、正文编辑、Agent 面板、流式生成 | 三栏工作台（主界面） |
| **Continuity** 一致性 | 专名表、角色状态、伏笔账本、违规清单 | 表格 + 告警列表 |
| **Adapt** 改编 | 章节 → 剧本（场景/角色/情绪/音效） | 双栏对照 |
| **Voice** 配音 | 选角（F0 实测）、合成、时间轴、混音、导出 | 时间轴 + 试听 |
| **Providers** 模型 | 厂商、密钥、模型能力、路由策略、用量成本 | 列表 + 表单 |
| **Settings** 设置 | 主题、快捷键、存储路径、备份 | 常规设置页 |

---

## 5. 小说项目分解

**文件是真相源，数据库只是索引。**

```
<项目根>/
├─ project.json                  # 元信息 + schema 版本
├─ blueprint/
│  ├─ premise.md                 # logline + 标签 + 目标篇幅
│  ├─ structure.json             # 阶段表 + 节奏参数（首次兑现位置、间隔章数）
│  ├─ motifs.json                # 母题选择
│  ├─ characters.json            # 角色卡（含 voice_anchor，供 TTS 直接复用）
│  └─ relations.json             # 关系轴 + 知情矩阵
├─ outline/v01/ch001.plan.json   # 章节计划：场景 / 目标 / 欠账 / 钩子
├─ manuscript/v01/ch001.md       # 正文，纯 Markdown
├─ continuity/
│  ├─ entities.json              # 专名表
│  ├─ state.json                 # 角色状态（带 version）
│  └─ ledger.json                # 伏笔账本
├─ style/voice.md                # 风格指纹：句长分布 / 口癖 / 用词黑名单
├─ chat/session.json             # Agent 会话：指令 / 步骤 / 结论（最近 200 轮）
├─ script/ch001.script.json      # 转剧本产物
├─ audio/ch001/                  # 配音产物（lines.json + wav）
└─ .snevol/                      # 索引 DB / 缓存 / 日志（可删）
```

三点设计取舍：

- **正文用 Markdown 不用 JSON**：要能 git diff、能手改、能被 Typora/Obsidian 打开。
- **一卷一目录**：长篇 300 章平铺会崩，卷是天然分界。
- **`voice_anchor` 写在角色卡里**：转剧本选角时直接读，不再二次配置。

---

## 6. 三大功能的实现路径

### 6.1 写作（从零）

`导入 premise` → Director 出蓝图（**人工确认闸门**）→ Architect 展开前 3 章 plan → Writer 逐场落笔 → Critic 标注 → Continuity 校验 → 落盘。

人工闸门只放在蓝图和卷规划两处，其余全自动。全自动会失控，处处人工会累死。

### 6.2 续写 / 改写（接入已有文本）

```
导入 TXT/EPUB → 自动分章（正则 + 字数均衡）→ 提取风格指纹（句长分布/高频词/对话占比/口癖）
→ 建立专名表与角色卡（LLM 抽取 + 人工确认）→ 续写 / 改写
```

**改写走沙箱**：产物写 `manuscript/v01/ch001.rewrite-<ts>.md`，**绝不覆盖原文**。人工 diff 后手动采纳。这是既有工程规范，不破例。

### 6.3 转剧本 + 配音

章节 → `script.json`：

```json
{
  "chapter_id": "ch001",
  "scenes": [{
    "id": "s1", "location": "LOC_阁楼", "time": "夜",
    "beats": [
      { "type": "line", "speaker": "CHAR_LIN", "text": "……", "emotion": "压抑", "pace": "slow", "sfx": ["door_creak"] },
      { "type": "action", "text": "他退后半步" }
    ]
  }]
}
```

选角不靠"音色名/性别标签"，靠**实测输出 F0**：同一句测试文本逐候选合成一次，测中位数，男女至少差一个八度、相邻角色 ≥1 半音。这条已经是踩过坑的硬结论，直接沿用。

---

## 7. 前端设计

### 7.1 布局：三栏工作台

```
┌──────────────┬──────────────────────────────────┬─────────────────┐
│ 项目树 260px  │  编辑器（居中，最大行宽 760px）    │  Agent 面板 380px │
│ 卷 / 章       │  衬线正文，行高 1.9，段首缩进 2 字  │  任务 / 流式 / 审阅 │
│ 底部全局搜索   │                                  │  token / 成本     │
└──────────────┴──────────────────────────────────┴─────────────────┘
                    ↑ 底部状态条：生成进度 / 模型 / 耗时 / 中断按钮
```

### 7.2 交互铁律

1. **Ctrl+K 命令面板**：新建章、生成、切模型、导出——一切可达。
2. **流式逐字插入正文**，不是转完再塞；`Esc` 立即中断，已生成部分保留。
3. **审阅建议走行内 gutter 标注**，不弹模态框（内嵌面板优先于模态，已有偏好）。
4. **长任务可后台**：切章不打断，底部状态条常驻进度。
5. **写时不阻塞**：生成中仍可滚动、可选中、可改别的章。

### 7.3 视觉

- 深色为默认（跟随 IDE）：底 `#0E1116`，面板 `#151A21`，分隔线 `#232A33`，正文 `#E6E1D8`（暖白，非纯白，长时间阅读不刺眼），强调色琥珀 `#D9A05B`。
- 正文用衬线（思源宋体 / 霞鹜文楷），UI 用无衬线。**正文和 UI 必须不同族**，否则没有"在写作"的感觉。
- 动效只用于：流式光标、面板折叠、任务状态切换。不做装饰性动画。

---

## 8. 落地阶段

| 阶段 | 内容 | 完成判据 |
|---|---|---|
| **P0** | 仓库基线 + 引擎骨架 + Flutter 骨架 + 三栏布局 | 两端能起来、能连通、能改主题色 |
| **P1** | LLM 厂商管理器 + 设置页 + 真实流式探测 | 至少 2 家厂商真实通流，用量落库 |
| **P2** | 项目文件模型 + 蓝图/章节编辑 + 手动写作闭环 | 能建项目、写章、存档、重开不丢 |
| **P3** | Director/Writer/Critic 编排 + 检查点续跑 | 一键生成一章，中途 kill 能续 |
| **P4** | Continuity 四条确定性校验 | 造 10 个已知错误，全部命中 |
| **P5** | 转剧本 + 选角 + TTS 混音 | 一章出成品音频 |
| **P6** | 导入已有小说 → 续写/改写沙箱 | 50 万字 TXT 能分章、能提取风格、能续写 |
