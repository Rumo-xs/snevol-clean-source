# Dart 后端架构（v2 规划）

> 目标不是把 16k 行 Python 翻译一遍，而是**把它的结构性问题顺手解决掉**。
> 判断标准：新架构下，Python 版里那些"必须靠锁和重试兜住"的地方，应该**在结构上不可能发生**。

---

## 一、先承认旧结构的三个病

| 病 | 证据（本机实测/代码事实） | 根因 |
|---|---|---|
| **单体 project.json** | 3000 条事实时 986KB，一次 `save()` 24ms；并发写要 `RLock` + `transaction` + `.bak` 三层兜底 | 元信息、章节索引、事实、角色状态、伏笔全在一个文件里，任何一处改动都要重写全量 |
| **记账是旁路** | `credit_ledger` 曾经一条都没有：渠道判定错、Agent 路径绕过 router、`run_id` 恒 0 —— 三个独立缺陷，症状完全一样（不显示） | 记账分散在 router 与 runner 两处，靠"事后回填"补齐 |
| **后台任务无统一抽象** | `jobs.py` 是事后补的；摘要/审阅/状态各自 `create_task`/线程 | 没有调度器，去重/限流/取消/可观测全靠每个调用点自觉 |

另外两条不是"病"但拖慢迭代：`runner.py` 1156 行、`store.py` 797 行、`routes_projects.py` 672 行 —— 一个文件里混了 3-4 种职责。

---

## 二、分层（依赖只能向下）

```
adapters/     HTTP（脚手架） · UI 直调 · LLM 客户端 · JetHub · 文件系统
     ↓
services/     用例：建书 / 写章 / 回落 / 审阅 / 装配上下文 / 对话 / 跑 Agent
     ↓
domain/       纯数据 + 不变量；无 IO，可单测（Book, Chapter, Fact, State, Budget…）
     ↑
store/        持久化（文件即真源）：读写、原子替换、日志追加、快照、修复
runtime/      调度器 · 取消令牌 · 记账 · 事件总线
```

**硬规矩**：`domain` 不许 import `store`；`store` 不许 import `services`；`services` 不直接碰 `File`。

| 目录 | 职责 | 对应 Python |
|---|---|---|
| `lib/domain/` | Book/Chapter/Debt/Fact/State/Character、id 规则、指纹、预算计算 | `project/store.py` 的模型 + `context.py` 的纯逻辑 |
| `lib/store/` | 书目录读写、原子写、`.bak`、快照、fact/state 日志、修复 | `project/store.py` 的 IO 面 |
| `lib/services/` | 每个用例一个文件；只编排 domain + store + llm | `routes_projects.py` 里塞着的业务 |
| `lib/runtime/` | JobQueue、CancelToken、CallRecord、EventBus | `jobs.py` + 散落的 `create_task`/线程 |
| `lib/llm/` | 厂商声明、协议适配、SSE 解析、降级链、熔断 | `llm/` |
| `lib/adapters/` | HTTP 路由、JSON 编解码、错误映射 | `api/` |

---

## 三、数据布局 v2：把写放大砍掉

```
project/归墟/
├─ book.json              # 身份/元信息/卷/伏笔账本（< 8KB，改它很便宜）
├─ chapters/ch001.md      # 正文（已如此）
├─ memory/
│  ├─ facts.jsonl         # 只追加，一行一条事实（含 chapter/source_hash）
│  └─ states.jsonl        # 只追加，一行一个角色-章状态
├─ chat/turns.jsonl       # 只追加，一轮一行
├─ .history/ch001/…       # 写前快照（已如此）
└─ .trash/                # 删章进垃圾桶（不再直接 unlink）
```

**为什么拆**：写一章只动 `chapters/chNNN.md` 与 `book.json` 的一行（章节索引），事实/状态各自追加。
于是「后台回落写事实」和「用户保存正文」**物理上不再争同一个文件** —— 锁只需要保护单个文件的替换，不需要保护"整本书"。

**代价与对策**：

| 代价 | 对策 |
|---|---|
| 读要合并多层 | 内存里保留 `BookSnapshot`（一次读、按 mtime/版本号失效），对外只暴露快照 |
| 日志无限增长 | 每 200 行或 1MB 触发 compaction：重写成当前状态；compact 期间写临时文件再替换 |
| 两个实现互操作断了 | **v1 格式先做到 byte 级一致**（已完成）；v2 单独一个里程碑，配迁移工具 |
| 迁移有风险 | 迁移前把整本书目录 copy 到 `.migrate-backup-<时间戳>/`，迁移幂等（看 `book.json.version`） |

版本策略：`book.json.version: 1|2`。v2 之后 `project.json` 不再写（保留只读兼容，读 v1 时自动升级）。

---

## 四、运行逻辑：一次「写一章」到底发生什么

```
UI ──writeChapter(pid, cid, text)──▶ services/chapters.write
      ① 校验（pid/cid/大小）            ← domain 纯函数
      ② 与磁盘旧文比 hash；不同 → store.snapshot（丢 .history）
      ③ 原子写 chapters/cid.md
      ④ 更新 book.json 里该章的 {words, hash, updated}
      ⑤ 若 words ≥ 200 且 hash ≠ absorbed_hash
             → runtime.jobs.enqueue(Absorb, key = "absorb:pid:cid:hash",
                                    priority = background, deadline = 180s)
      ⑥ 返回 Chapter（含 words/hash），并 emit ChapterSaved
```

**回落（后台）**

```
jobs.run(Absorb)
  ├─ 读正文（store）
  ├─ 并发三路：facts / states / digest（每路带 CancelToken、超时、成本记录）
  ├─ 一次事务：append memory/facts.jsonl + states.jsonl；book.json 记 summary/beats/cast/absorbed_hash
  └─ emit MemoryUpdated（UI 增量刷新）
```

**关键点（这是精炼掉的复杂度）**

| 旧做法 | 新做法 |
|---|---|
| 每次保存都可能叠 N 个 `create_task` | 队列按 key 去重：同一个 `pid:cid:hash` 永远只有一个 job |
| 用 `absorbed_hash` 字段判断是否重抽 | 幂等键本身就是 hash —— 保存在判断之前完成，判断在入队时做 |
| 回落写回要 `RLock` + 重读 + 比对快照 | 写的是各自独立的日志文件，追加不需要跨文件锁 |
| 超时靠 `asyncio.wait_for` 各处补 | 队列统一 deadline，超时即取消令牌，job 记 `timedOut` |
| 记账靠调用方记得传 `project_id` | runtime 统一采集 `CallRecord`，service 只声明"当前上下文" |

**取消**：`CancelToken` 从 UI/HTTP 一路传到 SSE 读取循环。取消后：
- 不写半截正文（写是原子的，取消发生在写之前或之后）
- job 状态置 `cancelled`，事件通知 UI
- 已花的 token 仍然记账（真花了就要算）

**记账**：每次模型调用产出 `CallRecord{bookId, purpose, provider, model, ms, in/out/cached, creditsBefore/After}`。
落 `usage.jsonl`（按书分文件）+ 全局索引。**一次调用一条，不靠回填**。
积分差分由 runtime 在调用前后各读一次余额快照——这是唯一"有副作用"的记账步骤，失败只影响积分字段，不影响 token 字段。

---

## 五、上下文装配：变成纯函数

```
ContextPack assemble(BookSnapshot book, TaskSpec task, Budget budget, KnowledgeHits hits)
```

- 输入全是值对象，**不读盘**（知识检索结果由调用方传入）；
- 输出带逐块明细 `blocks[{key, label, chars, tokens, clipped}]`，UI 的圆饼直接吃它；
- 预算表从 `context.py` 的 14 个 key 保留（实测够用），但改成 `Budget.of(task)` 可覆盖；
- 因为是纯函数，可以：单测穷举、UI 预览"如果现在生成会喂什么"、A/B 不同预算策略。

---

## 六、要删掉的东西（进程边界的税）

| 旧物 | 现在为什么存在 | 新版 |
|---|---|---|
| `main.py` 端口协商 + stdout 握手 + `app.pid` | Flutter 要拉起独立引擎进程 | **已删**（默认进程内；启动器只留 external 分支） |
| `x-snevol-token` 鉴权 | 本机 HTTP 暴露面 | 只在 HTTP 适配器里保留（测试/远程用） |
| `lifecycle.watch_parent()` | 父进程死了引擎要退 | **删** |
| `single_instance` 锁 | 两个引擎不能同时写库 | 保留（多开窗口仍要防） |
| `jobs` 轮询接口 `/v1/system/jobs` | 后台任务看不见 | 改成事件流 `Stream<EngineEvent>` |
| `routes_system.pick`（tkinter） | 没有文件选择插件 | 换平台原生（桌面 Win32 / 移动 SAF） |
| uvicorn + FastAPI | 应用服务器 | **删**（HTTP 适配器改用 `dart:io HttpServer`，只在测试/远程时启动） |
| SSE `/v1/agent/run` | 跨进程流式 | 进程内 `Stream`；SSE 留作远程场景 |

---

## 七、迁移路线（strangler，每步都能停下来）

| 里程碑 | 内容 | 完成判据 | 状态 |
|---|---|---|---|
| M0 | 编码/路径/id + 存储 + 落盘格式 | 与 Python 逐字节一致 | ✅ |
| M1 | HTTP 适配器（脚手架）+ Python 客户端验收 | wire_check 13 项 | ✅ |
| M2 | 把 `t15_http` 的鉴权/并发/体积/穿越**接到 Dart** | 同一份 Python 用例压 Dart 通过 | ✅ 10/10 |
| M3 | `book.json` 拆分 + facts/states 日志（v2） | 迁移幂等；老书懒升级 | ✅ |
| M4 | runtime：JobQueue + CancelToken + UsageLog | 幂等/取消/记账三个专项 | ✅ |
| M5 | LLM 层（4 协议 + SSE + 降级 + 熔断） | mock 上游全绿 | ◐ OpenAI 兼容 + **Anthropic** 已通；Gemini 未做，熔断未做 |
| M6 | 上下文装配（纯函数）+ 写作用例 | 与 Python 同一本书装配结果 diff | ✅ 装配（14 段预算）+ **知识库 BM25**（与 Python 同结构互读） |
| M7 | Agent（工具/循环/子代理/预算） | 一轮真实对话 + 工具调用回归 | ✅ 循环 + 10 工具 + **子代理**（researcher/editor/continuity） |
| M8 | 界面切进程内直调，删 HTTP 适配器 | 前端不再有端口/token | ✅ 默认进程内（`LocalEngine`，0.97ms/次）；HTTP 仅在连外部引擎时启用 |

**M0–M4 的验收命令**（都在 `engine_dart/` 下）：

```bash
dart run bin/selftest.dart        # 106 项：编码/命名/存储/v2/迁移/runtime
dart run bin/httptest.dart        # 24 项：鉴权/并发/体积/穿越/SSE/删除
python tools/wire_check.py        # 13 项：换 Python 客户端打 Dart 引擎
python tools/parity_store.py      # 与 Python 逐字节比对（v1 格式）
# 再用现有压测压 Dart（v1 或 v2 都行）：
dart run bin/serve.dart --port 8802 --token <DEV_TOKEN_PLACEHOLDER> --projects <库> --format v2 &
SNEVOL_ENGINE_URL=http://127.0.0.1:8802 SNEVOL_ENGINE_TOKEN=<DEV_TOKEN_PLACEHOLDER> \
  python -m tests.stress.runner --only http      # 10/10
```

**M3 之前的铁律**：数据格式保持 v1。先证明"能等价"，再谈"更好"——顺序颠倒就没法判断问题出在重构还是格式。

---

## 八、每层怎么证明是对的

| 层 | 判据 |
|---|---|
| domain | 纯函数单测（id 规则、指纹、预算裁剪），不碰磁盘 |
| store | 与 Python 逐字节 parity（已有）；崩溃/并发用例（`.bak`、快照轮转、孤儿 md） |
| runtime | 同一 key 并发入队只跑一次；取消后 0 副作用；记账条数 = 调用次数 |
| llm | mock 上游：坏 JSON / 500 / 429 / 空流 / 500 分片 / tool_calls 分片 |
| services | 端到端：建书→写章→回落→查事实，落盘结果可断言 |
| adapters | wire_check（Python 客户端）+ Dart httptest |

---

## 九、风险

| 风险 | 处置 |
|---|---|
| v2 拆文件后，"整本书一次读"变慢 | 保留 `BookSnapshot` 内存缓存 + 按章懒加载；大书实测（34 章/2MB）作基线 |
| 日志 compaction 写坏 | compact 走"临时文件 + 原子替换 + `.bak`"，与 book.json 同一套 |
| 两个实现长期并存导致漂移 | M8 之前每次改 Python 都要跑 parity；M8 之后 Python 冻结只作参照 |
| 记账采集放在 runtime 会不会漏 | 所有模型调用**只能**经过 `llm.call()` 一个入口（make it the only door），CI 加一条 grep 断言 |
