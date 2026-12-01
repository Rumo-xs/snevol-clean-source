# snevol-clean-source

> 脱敏后的作品集源码副本。已移除业务小说正文、运行态会话、构建产物、密钥、个人路径与不适内容；密钥 / 手机号 / 绝对路径 / 弱口令 / 不适术语残留扫描 **0 命中**。详细规则随求职材料单独交付。

写长篇小说的工作台。Flutter 桌面端 + Python 编排引擎，多 agent 协作，可转剧本配音。

架构与决策见 [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)。

---

## 当前状态（P0 已完成）

已跑通、可复现的部分：

- 仓库基线、git 初始化
- Flutter 3.44.6 Windows 桌面端，三栏工作台，暗色主题，衬线正文排版
- Python 引擎：本地 HTTP 服务、端口协商、握手、token 鉴权
- **LLM 厂商管理器**：9 家厂商声明式配置、4 种协议适配、能力路由、失败降级、用量记账
- **知识库**：txt/md/docx/epub 导入、标题感知分块、BM25 检索、作用域过滤、装配预览
- **技能包**：SKILL.md 标准协议、目录/zip 安装、三级渐进披露、Agent 按需读取
- **自拉起引擎**：exe 双击即可用，自动发现 / 复用 / 拉起引擎并读握手，退出时回收
- 工作区读写（稿件真实落盘，路径越界防护）
- **导出整本**：一键生成 `<书>/exports/书名-时间.md`（卷/章标题 + 正文）
- **删除单轮会话**：鼠标移到某一轮上出现「删除这一轮」，只删记录不动正文
- **书库体检与修复**：`GET /v1/system/integrity` 对账「目录里记的书 vs 盘上的文件」，
  `POST /v1/system/integrity/repair` 修（孤儿正文只挪不删；坏 `project.json` 从 `.bak` 恢复）
- 界面测试 109/109；引擎单测 137/137；压力测试 100 条五轮（连跑两遍 200/200）

尚未实现（按阶段推进）：

- Agent 编排内核（DAG / 检查点 / 世界状态）— P3
- 蓝图、一致性、改编、配音四个页面 — P2/P4/P5
- 真实 LLM 端到端生成（**需要配置 API Key 后验证**）

---

## 快速开始

前置：Flutter 3.44.6 在 `<SDK_ROOT>\flutter`，Python 3.12 在 `<SDK_ROOT>\python`。

**只允许一个实例**：重复双击只会把已开的窗口提到前台（最小化也会恢复），不会起第二个进程——
两个窗口就是两个引擎，会同时写同一个 `project/` 目录。界面被强杀时引擎也会跟着退出，不留孤儿。

**双击 `build\windows\x64\runner\Debug\snevol.exe` 就能用** —— 界面会自己找引擎：
环境里给了 `SNEVOL_PORT` / `SNEVOL_ENGINE_URL` 就用它，没有就探测 8787（要求接口齐全才复用），
再没有就用随机端口拉起 `engine\.venv` 里的引擎，拿到握手里的端口与 token 再连。
退出窗口时把自己拉起的引擎一起关掉。启动失败会在启动页显示退出码与最后几行日志。

**也可以双击 `scripts\dev.bat`**：它先建 venv、装依赖、起引擎（8787）、需要时构建前端，
再把端口和 token 通过环境变量交给界面。引擎日志在 `.runtime\engine.log`。

带参数跑（在终端里）：

```bash
python scripts/dev.py --build          # 强制重建前端
python scripts/dev.py --engine-only    # 只起引擎，方便 curl 调试
python scripts/dev.py --app-only       # 只开界面（引擎已在跑）
```

手动分步（调试时用）：

```bash
# 1. 引擎依赖（首次）
cd engine
/e/prc/huanjing/python/python.exe -m venv .venv
./.venv/Scripts/python.exe -m pip install fastapi uvicorn httpx pydantic jsonschema -i https://pypi.tuna.tsinghua.edu.cn/simple

# 2. 起引擎
SNEVOL_HOME=./.runtime ./.venv/Scripts/python.exe -m snevol.main --port 8787 --token <DEV_TOKEN_PLACEHOLDER>

# 3. 起界面（另开一个终端）
cd app
/e/prc/huanjing/flutter/bin/flutter.bat build windows --debug
./build/windows/x64/runner/Debug/snevol.exe
```

> 引擎已在 8787 上跑着时，`dev.py` 会直接复用，不会重复起进程。

跑测试：

```bash
cd app
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
  /e/prc/huanjing/flutter/bin/flutter.bat test

# 引擎单测（137 条）
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
  engine/.venv/Scripts/python.exe -m unittest discover -s tests -t . -p "test_*.py"

# 压力测试（100 条，五轮：base / http / data / eventloop / integrity）
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
  engine/.venv/Scripts/python.exe -m tests.stress.runner
```

> 清代理是必须的：`flutter_tester` 走 WebSocket，被 `http_proxy` 拦截会直接报
> `Invalid WebSocket upgrade request`。压测的 HTTP 轮同理（客户端 `trust_env=False`）。

压测在**隔离运行态**里跑（`.runtime/stress-home`），不碰你的书库与用量账本；
体系、判据与这一轮修掉的缺陷见 [`docs/STRESS.md`](docs/STRESS.md)。

---

## Agent 模式（默认）

右侧面板是对话式的：你只说一句要做什么，`Ctrl+Enter` 发送。

> 把第一章的伏笔收一下，顺便补上角色卡

Agent 会自己拆解：查设定 → 读相关章节 → 改文件 → 重算摘要。每一步按时间摊在对话里，
结论接在最后。**没有「单次指令 / 多 Agent」两档**——两个入口做的事本来就一样，
多 Agent 连写收进了输入框左边的「+」菜单（那里还有知识库 / 技能包 / 危险操作开关）。
审阅、上下文构成、请求日志、运行轨迹收进右上角的调节图标，不再占用对话区。

**模型选择**按厂商分组、固定高度可滚；**再点一次当前选中的模型**（或菜单右上角齿轮）
打开该模型的档位设置：
| 档位 | 取值 | 实际作用 |
|---|---|---|
| 上下文档位 | 300K / 1M | 单次运行的 token 上限：150k / 500k |
| 推理强度 | 低 / 中 / 高（可不指定） | 随请求发送 `reasoning_effort`；只对声明了 `reasoning` 能力的模型发，避免网关 400 |

档位存在 `%LOCALAPPDATA%\Snevol\preferences.json`，换模型各存各的，重启后还在。

**会话是这本书的资产**：每一轮落盘到 `<项目>/chat/session.json`，重开项目还在；
下一轮请求会把最近 6 轮（≤6k 字符）作为历史消息带给模型，所以「继续」「按刚才说的」
能接上。只回灌「用户说了什么 + 最终结论」，不回放工具调用协议结构 —— 半截 tool_calls
会让模型读到残废的 JSON。对话区按聊天来排：你说的话在右侧（带时间），AI 的执行过程折叠成「执行过程 · N 步」——
跑的时候展开，跑完收起，不再把十几行工具调用糊在屏幕上；往上翻会出现「回到最新」。
鼠标移到某一轮上可以「重新填入」（把指令放回输入框改一改再跑）或「删除这一轮」。
`+` 菜单里可以清空整个会话。
写作工具栏的「导出」会把整本书拼成一份 Markdown，落在 `<书>/exports/`。

它有 **20 个工具**，能读写项目的全部结构：

| 类别 | 工具 |
|---|---|
| 读 | `get_setting` `list_outline` `read_chapter` `search_text` |
| 写正文 | `write_chapter`（append/replace）`create_chapter` |
| 写设定 | `update_character` `update_volume` `update_project` |
| 伏笔 | `add_debt` `resolve_debt` |
| 章节计划 | `set_chapter_plan` |
| 维护 | `refresh_summary` |
| 知识库 | `search_knowledge` `read_knowledge` `list_knowledge` `write_knowledge` |
| 技能包 | `list_skills` `load_skill` `read_skill_file` |

所以它不只能写正文，也能补角色卡、改卷摘要、记伏笔、调整章节视角。
**前提是你选的模型支持 function calling**（本机实测 trae/kimi-k3、DeepSeek-V4-Pro、
CodeBuddy DS v4.1、GLM-5.3 都支持）。Anthropic / Gemini 协议暂不支持 Agent 模式。

## 上下文分层（防爆上下文与幻觉漂移）

**生成时不会把全文丢给模型。** 引擎按层装配，只喂"这一章需要知道的"：

| 层 | 内容 | 预算 |
|---|---|---|
| L0 全书前提 | `project.premise` | 500 字 |
| L1 角色卡 | 人物 + 一句话人设 | 700 字 |
| L2 章节索引 | 每章摘要（保存时后台生成 80 字） | 1100 字 |
| L3 上一章结尾 | 原文末尾 | 800 字 |
| L4 本章已有正文 | 原文末尾 | 900 字 |
| L5 知识库 | 用户资料，按作用域过滤 + BM25 命中 | 560 token |
| L6 技能规范 | SKILL.md 索引常驻，正文按命中加载 | 索引 1800 字 / 正文 15000 字 |

实测写第二章：上下文 **592 字**，不是整篇几万字。装配结果会随请求回推给界面，
在「上下文构成」里能看到每一层占多少。

## 任务类型

写死的"只输出正文"会导致「让它总结剧情，它给你续写一段」。现在按任务切换提示词与上下文：

| 类型 | 用途 | 装配哪些层 |
|---|---|---|
| 自动判断 | 让模型自己识别意图 | 全层 |
| 续写正文 | 写下一段 | L0–L4 |
| 总结剧情 | 归纳已有内容 | L0 + **目标章原文** |
| 分析评价 | 提意见、找问题 | L0 / L1 / L2 |
| 润色改写 | 改选中片段 | L0 / L1 + 选中 |
| 问答 | 直接回答 | L0 / L1 |

提示词在 `engine/prompts/zh/tasks.json`，改完下次调用即生效。

## 知识库

编辑器顶栏「知识库」按钮（弹框）放的是**作者给的依据**：世界观、人物小传、设定补丁、参考资料。
和「已确立事实」不是一回事 —— 后者是引擎从正文里抽的，回答"已经写了什么"。

- **导入**：`.txt / .md / .docx / .epub / .html`，也可直接粘贴。中文 txt 自动回落 GB18030。
- **分块**：按 Markdown 标题与空行切段，700 字/块，跨块带 180 字重叠。出处精确到小节。
- **检索**：中文 bigram + BM25，专名精确命中；零依赖、可复现，不引入向量库。
- **作用域**：全书 / 仅某卷 / 仅某章 / 跟某角色走。写第一卷时不会喂第三卷的设定。
- **预算**：默认 560 token，常驻文档最多占 45%。资料永远挤不掉正文与最近章节。
- **可验证**：「检索测试」用的是生成时的同一个检索器；「看装配效果」返回的就是
  实际会喂进去的那段文本。

```
<项目>/knowledge/
├─ index.json          元信息（标题、作用域、开关、字数、块数）
├─ text/k001.md        抽取后的纯文本
└─ originals/k001.docx 原始副本
```

Agent 另有 `list_knowledge` / `search_knowledge` / `read_knowledge` 三个只读工具，
以及 `write_knowledge`：它可以把整理好的设定沉淀成资料，但**只能建/改自己整理（AI 整理）的条目**，
用户手写或导入的资料会被拒绝——依据不该由模型自己伪造。AI 写入的条目在列表和上下文里都标注来源。

## 技能包（SKILL.md 协议）

编辑器顶栏「技能包」按钮（弹框）按标准 skill 协议装载写作规范：

```
my-skill/
├─ SKILL.md          # frontmatter: name / description / whenToUse，后面是正文
└─ reference/*.md    # 分册，按需读
```

- **安装**：选目录、选 zip、或粘贴 SKILL.md。多层嵌套的包会逐层下钻找 SKILL.md。
- **落盘**：原样复制到 `<项目>/skills/<slug>/`，reference 一并保留；越界路径与压缩炸弹会被拒。
- **渐进披露**：索引（name + description）常驻 → 正文按命中/自动加载展开 → 分册由 Agent 按需读。
- **成本可见**：`自动加载` 打开时每次写作多花约 `字数/1.6` token，界面上直接标出来。

Agent 侧：`list_skills` / `load_skill` / `read_skill_file`。

设计与取舍见 [`docs/KNOWLEDGE_AND_SKILLS.md`](docs/KNOWLEDGE_AND_SKILLS.md)。


## 一书一目录

书库在**仓库根的 `project/`**（exe 单独拷走时退回 exe 同级），目录名就是书名，拷走就是整本书：

```
project\门后\
├─ project.json          # 书名、前提、角色卡、章节目录（含摘要）
├─ chapters\ch001.md     # 正文
├─ knowledge\            # 这本书的知识库
├─ skills\               # 这本书的技能包
├─ chat\session.json     # 这本书的 Agent 会话
└─ .trace\               # 运行轨迹
```

所有读写都带 `project_id`，切换项目时前端整体清空状态 —— 多本书之间不共享任何数据。
用量也按书归属（`llm_runs.project_id`），**永久保存、不按天数截断**；底部状态栏点开就是这本书的
各模型消耗。第一次切到新目录时，引擎会把旧 `运行态/projects/project-xxxx` 里的书按书名复制过来。


## 配置厂商与模型

三种方式，任选，都立即生效（热重载，不用重启引擎）：

**A. 界面里改**（推荐）——「模型」页 → 右上角「添加厂商」，或卡片右侧的「编辑」。
可改 base_url、协议、密钥，以及逐个模型改 id / 上下文长度 / 能力标签 / 价格。
写入落在 `%LOCALAPPDATA%\Snevol\providers\*.json`，**不动仓库里的出厂配置**；
编辑内置厂商会在用户层生成覆盖副本，卡片上标「已覆盖」，内置原件删不掉。

**B. 环境变量**（引擎启动前设置）

```
DEEPSEEK_API_KEY / OPENAI_API_KEY / ANTHROPIC_API_KEY / MOONSHOT_API_KEY
ZHIPU_API_KEY / GEMINI_API_KEY / SILICONFLOW_API_KEY / OPENROUTER_API_KEY
```

**C. 统一凭据目录 `data/config/key/`**

一个 ref 一个 JSON 文件，文件名就是 ref：

```
%LOCALAPPDATA%\Snevol\data\config\key\DEEPSEEK_API_KEY.json
{ "ref": "DEEPSEEK_API_KEY", "key": "sk-xxxx", "updated_at": "2026-10-30T15:50:00" }
```

为什么不再用一个 `secrets.json`：单文件写坏会连带所有厂商一起 401；
拆成一 ref 一文件后，单条损坏只影响自己，也方便单独备份与审计。
旧的 `secrets.json` 会在首次读取时自动拆成若干文件，并改名为
`secrets.json.migrated`（两份并存时容易读到旧值，实测踩过）。

`data/config/` 下还放凭据备份（`backups/jethub-*.json`，由 JetHub 导出接口写入）。

配好后点模型行的「探测」——发一条 `max_tokens=1` 的真实请求，确认端点、密钥、模型名三者都对。
**这是唯一可信的验证方式**，别靠猜。

> 只要是对 OpenAI 兼容的端点（one-api / new-api / 自建网关 / vLLM / LM Studio），
> 协议选 `openai`、填 base_url 和 key 就能用，不需要改任何代码。

### 界面怎么走（2026-10-30 整合后）

设置 › 模型厂商是一屏 master-detail，不再有展开卡片：

- **左栏选厂商** → **右栏看这家的模型**
- 密钥、从上游获取、编辑、复制、删除，全部在这一家的标题行
- 点模型行 → 行内改「上下文输入 / 单次输出 / 能力标签」，保存只回写这一家
- 顶部搜索框跨厂商搜（厂商名或模型名），命中模型时左栏只剩包含它的厂商
- 侧载厂商（`jethub`）只读：模型表由宿主同步，标题行不给编辑/删除入口，
  免得改完被下次启动覆盖

### 本地名 vs 上游名

网关的模型名通常带前缀，而且不可猜：

```
deepseek-official/deepseek-v4-flash
jet/buddy/deepseek-v4-flash
aggregate/auto
```

所以模型有两个名字：`id` 是本地标识（可以起短名），`api_id` 是真正发给上游的。
`api_id` 留空就等于 `id`。

**两个入口，都能自动获取上游模型：**

| 入口 | 行为 |
|---|---|
| **模型页顶部「从上游获取」** | 选厂商 → 勾选模型 → **直接写入并保存**，不用进编辑器 |
| **编辑器里的「拉取」** | 加到草稿，点「保存」才生效（适合同时改 base_url、密钥等） |

已存在的模型会标「已添加」并置灰，不会重复写入。

加入时会**按模型名自动推断能力标签**：`kimi` / `glm` / `qwen` / `deepseek` / `gpt` / `claude`
等自动带上 `long_form + json`，含 `code` 的加 `tools`，含 `think` 的加 `reasoning`。
这一步不能省——`caps` 为空的模型永远不会被路由选中，加进来等于没加。

---

## 内置 JetHub（侧载，免配置）

本机的 **JetHub 宿主**：一个把 `dsh-codearts-auth` 插件装进 cordis 容器、聚合 8 个渠道账号
（buddy / workbuddy / codearts / trae / qodercn / opencode …）、再对外开一个
**OpenAI 兼容网关**的独立程序。引擎启动时自动把它当成一家厂商接进来，
**不需要填密钥、不需要联外网**。

> 它不是 GitHub 上的开源项目 —— 公开仓库里没有任何 LLM 网关叫 `jethub`
> （同名的是 Home Assistant 的 fork 和 DOMjudge 判题机监控）。这份东西是本地自建的宿主。

**宿主在哪**：仓库内 `jethub/` 已不存在，默认用现役宿主 `E:/harness/1/jethub`
（凭据池在它自己的 `data/`）。查目录顺序：`SNEVOL_JETHUB_ROOT` → 仓库内 `jethub/`
→ `E:/harness/1/jethub`。想换宿主只设这一个环境变量。

**接的方式**（`engine/snevol/llm/jethub_sidecar.py`）：

| 环节 | 做法 |
|---|---|
| 拉起 | 优先 `node <root>/build/main.cjs`；退而求其次 `<root>/jethub-gw.exe`，再退 `<root>/jethub.exe`。`JETHUB_PORT=8471`、`DSH_OPENAI_GATEWAY_PORT=8472`，避开它自己的 8420 |
| 网关 | 必须带 `DSH_OPENAI_GATEWAY_ENABLED=1`，否则 `enabled:true` 也只是落盘、不监听 |
| 密钥 | 读 `<root>/data/openai-gateway/api-key`，写进 `JETHUB_API_KEY` + `data/config/key/JETHUB_API_KEY.json`，厂商声明只引用这个键 |
| 目录 | 拉 `GET /v1/models` 全量（实测 196 条，排除 `workbuddy/*` 后 164 条）写进用户层 `providers/jethub.json`，按渠道推断能力标签 |
| 回收 | 只回收自己拉起的实例；用户手开的那份不动 |

**为什么优先 `node build/main.cjs` 而不是 exe**：`llm.stream` 补丁只存在于
`build/main.cjs`（2026-10-24 版），`src/` 里没有；而现存的 `jethub.exe`（10-12 产物）
的 `llm` 桩**没有 `stream`** —— 网关一收 `/v1/chat/completions` 就报
`options.llm.stream is not a function`（实测流式/非流式都中招）。main.cjs 本身是双模的
（`sea.isSea()` 判定根目录与 UI 资源），所以直接用 node 跑这份 bundle 即可，
既拿到补丁又不用重打 SEA。重新打成 exe 也能用，命名 `jethub-gw.exe` 会被优先识别。

**开关**：

- `SNEVOL_JETHUB=0` —— 不侧载，当成普通外部厂商
- `SNEVOL_JETHUB_ROOT` —— 换宿主目录
- `SNEVOL_NODE` —— 指定 node（默认 PATH → WorkBuddy 托管 node → `C:\Program Files\nodejs`）
- `SNEVOL_JETHUB_RPC_PORT` / `SNEVOL_JETHUB_GW_PORT` —— 换端口（换了要同步 `base_url`）

**两个已知边界**：

1. **冷启动窗口**：宿主从进程起到网关绑端口约 5 秒。这期间目录是上一次落盘的、
   分数还是最高的（零价），选中就是 401。所以 `registry.candidates()` 有一道就绪门
   （`_jethub_ready()`），没就绪先回落云厂商。
2. **目录每次启动被覆盖**：`providers/jethub.json` 是同步产物，手改会被下次启动盖掉。
   要固定模型请改 `engine/providers/jethub.json` 的出厂声明。

渠道是账号制：某个渠道的令牌过期时，那批模型会 502（如 codearts 的
`STS5.1806`）。`buddy`（国内版）实测可用；`workbuddy`（国际版）逐条 400
`request illegal`，已从目录里排除。

### 厂商直连（`protocol: "vendor"`）

JetHub 只当**登录工具**：扫码登录后它把凭据写进 `data/config/key/credentials.yaml`，
<NICKNAME>自己拿这份凭据直连厂商，请求不再经过 JetHub 网关。

```
engine/snevol/llm/vendors/
├── creds.py        只读凭据库（PyYAML 解析，含过期粗筛）
├── base.py         适配器骨架：错误分类 / SSE 解析 / 连接池
├── codebuddy.py    buddy + workbuddy（同一协议，按凭据域名切换 base）
├── opencode.py     静态 api_key + OpenAI 兼容端点
└── __init__.py     id → adapter 注册表
engine/snevol/llm/protocols/vendor.py   接进路由：stream / call / stream_call / probe
engine/snevol/llm/vendor_sidecar.py     启动时：读凭据 → 拉目录 → 写厂商声明
```

**已实现的厂商**：`codebuddy`（= buddy 国内）、`workbuddy`（国际）、`opencode`、
`trae`（字节 SOLO 协议）。

| 厂商 | 直连协议要点 |
|---|---|
| CodeBuddy / WorkBuddy | `POST /v2/chat/completions`；强制流式、`developer`→`system`、扁平 `reasoning_effort` |
| OpenCode | 标准 OpenAI 兼容 + `x-opencode-session` 头 |
| TRAE | `POST /api/agent/v3/llm_utils_chat`（`trae-api-cn.mchost.guru`）；`Cloud-IDE-JWT` 三连 token 头 + `X-Uid/X-Device-Id/X-Machine-Id`；**自定义 SSE**（`event:output` / `token_usage` / `done` / `error`）；模型目录用 17 条兜底清单 |

**确认直连不了（附证据，见 `vendors/unsupported.py`）**：

- `qoder`：CN **没有**公开 OpenAI 兼容端点（`gateway/openapi.qoder.com.cn` 实测 503），
  现役走 `encryptedInferBase` 的**加密推理**，要先复现加密方案 → 继续走 JetHub。
- `codearts`：华为云 STS 三元组凭据（3 小时过期）+ `codearts.huaweicloud.com`
  portal 协议，每个请求还要按华为云规范签名 → 继续走 JetHub。

CodeBuddy 直连的四个坑（都有单测）：

| 坑 | 处理 |
|---|---|
| 上游拒绝非流式 | 强制 `stream: true`，非流式由上层把流收完 |
| `developer` 角色被判 `11128 unapproved channel` | 改写成 `system` |
| 嵌套 `reasoning` 对象会让它不思考 | 删掉，只留扁平 `reasoning_effort` |
| `stream_options` 会被 400 | 去掉，用量从最后一个 chunk 里取 |

**明确不支持**：工具调用（`tool_calls` 恒为空）。需要工具的 agent 任务继续走 JetHub 网关。

**不会抢用户配置**：若 `providers/<vendor>.json` 已存在且不是本侧载写的（例如你自己配过
`opencode` 的静态 key），侧载直接跳过，不覆盖、不删除。

**开关**：`SNEVOL_VENDOR_DIRECT=0` 关掉直连侧载。凭据清空后它会自动什么都不产出。

### 设置 › JetHub（渠道与账号管理）

设置里的第三个子标签，对应宿主自带的账号管理面板（原先只能在 DSH 内置面板里操作）。
**签到是外部动作：点一次执行一次，不做二次确认**（用户明确要求）。

引擎侧收口在 `engine/snevol/api/routes_jethub.py`（RPC 客户端 `llm/jethub_rpc.py`）：

| 接口 | 用途 |
|---|---|
| `GET /v1/jethub/summary` | 宿主路径 / 网关地址 / 目录条数 / 账号数 / 自动签到最近结论 |
| `GET /v1/jethub/channels` | 渠道列表（账号数、模型数、是否被目录排除、是否支持浏览器登录） |
| `GET /v1/jethub/accounts?channel=&credits=` | 账号 + 积分 + 订阅包；`credits=0` 回上次落库的快照（带 `credits_age`） |
| `POST /v1/jethub/checkin` | 起一个后台任务，立刻回 `job_id`；`grow=true` 才连成长任务 |
| `GET /v1/jethub/checkin/{job_id}` | 任务状态与结果（`state` / `claimed` / `results`） |
| `POST /v1/jethub/account/create` + `login/poll` | 新建账号：宿主开登录会话 → 前端外跳系统浏览器 → 轮询回填 |
| `POST /v1/jethub/backup/export` | 导出到 `data/config/backups/`，**只回路径** |

**三件事是「别让用户等」换来的**（2026-10-31 实测数据）：

| 用户动作 | 之前 | 现在 | 为什么 |
|---|---|---|---|
| 打开 JetHub 页 | ~1300ms 白等 | **4ms** | 宿主 RPC 的第一条连接要 1.3s（之后同连接 3–6ms）。引擎启动后台预热一次 |
| 看积分 | 每次都要手点「刷新积分」 | **3ms 直接有数** | 积分落 `credit_snapshot`，开页面先给上次的值 + 「N 分钟前」，超 60s 才静默补一次 |
| 签到（本渠道） | 45s 超时 → `503 宿主未响应` | **0.5s** | 之前传 `runTasks:true` 会连「成长中心任务」一起做（宿主注明单账号 90–270s、全串行）；现在默认只签到 |

成长任务没有砍掉，改成显式入口：「签到」按钮右边的小箭头 →「连成长任务一起领（较慢）」，
带 `budgetMs` 预算、走后台任务 + 轮询，不会再被前端 90 秒超时打断。

**静态 Key 渠道不给登录入口**：宿主的 `account.create` 只实现了
`buddy / workbuddy / codearts / lobsterai / qoder(qodercn) / trae / cline / loomy / raccoon /
minimax / zcode / gemini`（从 bundle 的条件链读出来的）。`opencode` 这类点「新建账号」
以前会拿到 `HTTP 400 · unknown provider: opencode`，现在引擎直接回一句人话，
界面上也不给这个按钮。

**积分记账（一轮一条）** 要三个环节都对上，缺一节界面上就是「不显示积分」：

| 环节 | 要求 | 曾经怎么坏的 |
|---|---|---|
| 渠道判定 | `credits.channel_of(spec, model)` | 只看厂商 quirks —— jethub 的渠道写在**模型名**里（`buddy/xxx`），于是整个网关判成「不计积分」 |
| 结算时机 | 一轮结束 `settle_async` | Agent 走 `openai_compat` 绕过 `llm.router`，那里才有结算，于是 Agent 烧的积分一条账单都没有 |
| 会话绑定 | `_record_usage` 回填 `_LAST_RUN_ID` | 从没赋值，每个 turn 的 `run_id` 都是 0，`/v1/credits/run/0` 查不到东西 |

差分口径：`used_total`（各订阅包「累计已用」之和，单调递增）优先，余额差兜底。
引擎启动时会先落一次基线，第一轮就能记账；账单落库后读会话时会自动补
`credits_used`，对话底部才会出现「积分 −12」。

**凭据放在哪（两套格式，故意的）**：

| 谁 | 位置 | 格式 |
|---|---|---|
| 内置 JetHub | `<宿主根>/data/config/key/credentials.yaml` | **YAML**：`dsh-credentials-local` 的写回是 YAML 文本拼接（`renderRecord`），强行改 JSON 得替换序列化函数，改坏了就登不进去 |
| 其它 LLM 厂商 | `<SNEVOL_HOME>/data/config/key/<REF>.json` | **JSON**，一 ref 一文件 |

宿主凭据路径由 bundle 里挂载时决定，可用 `JETHUB_CREDENTIALS_FILE` 覆盖。
改动位置：`build/main.cjs` 的 `ctx.plugin(LocalCredentialProvider, { path })` 与
`bootstrapFromCredentialRefs()` 各一处 —— 都是「路径」而非格式，所以写回仍是 YAML。

**渠道没账号 = 模型不可路由**：宿主的模型表是静态的（14 渠道 218 条），
跟"这个渠道现在有没有登录账号"是两回事。清空/过期账号后，侧载会给这些模型打
`deprecated` —— 自动路由不再选中它们，但显式点名 `jethub/buddy/xxx` 的老配置仍能解析。
`summary.catalog.models` 报的是网关**实际导出**的条数，`declared` 才是静态声明数。

**凭据不出引擎**：`gateway.getEnabled` 与 `backup.export` 的原始返回都带明文令牌，
前者在路由层遮成 `5gTz…JFVk`，后者直接落盘、只回文件路径，Flutter 侧拿不到明文。


---

## 目录

```
app/           Flutter 桌面端（lib/core 基础层，lib/features 业务页）
engine/        Python 引擎（api / llm / agents / project / continuity / audio / store）
engine/providers/   厂商声明式配置，一厂商一 JSON
contracts/     前后端共享的 JSON Schema
docs/          架构与决策
scripts/       启动与验收脚本
jethub/        侧载的 JetHub 宿主（二进制 + 凭据池，不入库）
.runtime/      运行态（工作区稿件、DB、日志），不入库
```

---

## 实测踩到的坑（都已在代码里处理）

| 坑 | 现象 | 处理 |
|---|---|---|
| `package:http` 单例 Client | 第二个请求起绝对 URI 被编码进 path，服务端收到 `GET http%3A//...` 返回 404 | 弃用，改 `dart:io HttpClient` |
| `http_proxy` 环境变量 | 同上；`flutter test` 报 `Invalid WebSocket upgrade request` | 客户端 `findProxy = DIRECT`；测试时清代理 |
| Flutter Windows 窗口 DPI | 按屏幕比例开窗，150% 缩放下物理尺寸溢出，右侧内容被裁 | 逻辑尺寸 = 物理尺寸 / scale |
| MSVC C4819 | `.cpp` 里的中文注释在代码页 936 下直接编译失败 | C++ 文件注释一律用英文 |
| 预置本地厂商 | 内置一个 Ollama 当示例，结果它免密钥、默认可用、还跑到候选前面，每次调用先白撞两次超时 | **已删掉**。本地厂商要用户在界面里自己加；`auth.type == "none"` 的厂商权重降到 0.3，排在云厂商之后 |
| 块状 `flutter build` 输出 | 构建失败时只看到 `Build process failed` | 看上一行 `error C....` |
