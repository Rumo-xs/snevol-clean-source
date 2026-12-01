# 外置大脑（Dart 引擎）

**结论**：给小说写作 agent 加了一层 OpenViking 风格的长期上下文，但**不引入 OpenViking 服务、不引入向量库、不额外烧一次模型调用**。它把已有的知识库、事实/状态、偏好、决策台账、会话、agent 经验映射成 `novel://` 分层目录，按需加载；每轮把 L0 摘要塞进上下文（预算 600 字），L1/L2 由模型用工具现取；每次会话归档成可读 Markdown，检索轨迹落盘可回看。

## 与 OpenViking 的对应关系

| OpenViking 机制 | 本实现 | 刻意差异 |
| --- | --- | --- |
| `viking://` 虚拟文件系统 | `novel://<pid>/resources|memory|agent|sessions` | 按书隔离；没有跨书全局命名空间（避免把别书人物带进正文） |
| L0 摘要 ~100 tok / L1 概览 ~2k tok / L2 原文 | L0 ≤110 字 / L1 ≤900 字 / L2 回源原文（≤6000 字） | L0/L1 **确定性生成**，不调 VLM；省一次模型调用 |
| 目录递归检索 | 先按 section 打分，再给叶节点打分；轨迹写 `brain/traces.jsonl` | 用中文 bigram BM25，不用 embedding（时间连续性 > 语义相似） |
| 会话提交后异步抽取记忆 | 每轮 `persistTurn` 归档 Markdown；「以后/不要/必须」抽进 `memory/inbox.jsonl` | 候选**不自动生效**；重要经验由 agent 调 `brain_commit` 显式写入 |
| `ov_find` / `ov_read` / `ov_session_commit` | `brain_find` / `brain_read` / `brain_commit` + `brain_tree` | 4 个工具，进导演面（默认可见） |

## 落盘结构

```
<root>/<pid>/brain/
  sessions/<turnId>.md       # 每轮会话归档：用户说了什么、用了什么工具、结果
  memory/entries.jsonl       # agent 显式提交的经验（append-only）
  memory/inbox.jsonl         # 从指令抽出的偏好候选，confirmed=false
  traces.jsonl               # 每次检索的 section 轨迹 + 命中 uri
```

**不落 nodes.json**：节点从账本现建，永不与真源漂移。L2 也现取，不缓存全文。

## 代码入口

| 位置 | 作用 |
| --- | --- |
| `engine_dart/lib/src/brain.dart` + `brain_index.dart` + `brain_memory.dart` | 核心：建树、BM25 检索、分层读取、提交、归档 |
| `engine_dart/lib/src/agent.dart:222,257,260,1842` | 每轮注入 L0；收尾归档会话 |
| `engine_dart/lib/src/context.dart:35,94,222` | 新增 `brain` 上下文块（600 字预算）与 `brainGuide` system 段 |
| `engine_dart/lib/src/tools.dart:556,562,574,583` + `:1726` | 4 个工具定义与执行 |
| `engine_dart/lib/src/routes_extra.dart:679,698` | `GET /v1/projects/:pid/brain`（树 + 最近 30 条轨迹）、`POST .../brain/find` |
| `engine_dart/prompts/zh/brain.json` | `sys.brain`：何时 L0→L1→L2、何时 commit；提示词外置，热加载 |

## 用法

1. 不确定大脑里有什么 → `brain_tree`（带每层摘要）。
2. 找东西 → `brain_find(query, scope)`，返回检索轨迹 + `novel://` 地址；`scope` 可传 `resources` / `memory` / `agent` / `sessions`。
3. 看细节 → `brain_read(uri, level="L1")`；不够再看 `L2`。**不要一次读多条 L2**。
4. 学到长期规则 → `brain_commit(kind="lesson|preference|experience|fact", title, content)`。

`search_knowledge` 与 `brain_find` 不是一回事：前者查这本书的设定资料，后者查跨会话的结论、经验、规矩和归档。

## 验证

```
dart run bin/brain_test.dart        # 17 项：建树 / 检索 / scope / 轨迹 / L2 回源 / 预算 / 工具面
dart analyze lib                    # 0 issues
```

已实测通过（2026-12-01）。端到端 `bin/writeflow_e2e.dart` 31/34 通过；失败 3 项是既有用例 H 的期望文案过时（代码空转阈值已改为 12 次且文案不含「空转」），与本改动无关。`bin/selftest.dart` 的 `kb/always 标记`、旧 `memtest.dart` 的 async 断言同样是工作区里此前就存在的问题。

## 边界 / 下一步

- **没有向量检索**：这是有意选择，`docs/ARCHITECTURE.md` 有踩坑记录。若将来要语义召回，应作为独立可开关层，不替换现有 BM25。
- **没有 LLM 自动抽取**：L0/L1 是确定性摘要，不会「越用越懂你」到那种程度；真正的经验靠 `brain_commit`。`inbox.jsonl` 的候选需要用户确认后才能进 `PrefsLedger`，避免固化错规则。
- **没有前端面板**：目前通过工具面和 HTTP 诊断端点访问。若要做 UI，直接消费 `GET .../brain` 的 `tree` / `traces` 即可，不要再写一套存储。
- 检索轨迹每次查询都追加；高频 agent 轮次下 `traces.jsonl` 会增长，后续可加按天分片或轮转。
