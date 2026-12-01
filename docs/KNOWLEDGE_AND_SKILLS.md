# 知识库与技能包

两条链路解决的是两件不同的事：

| | 回答的问题 | 存什么 | 谁写 | 进上下文的方式 |
|---|---|---|---|---|
| **知识库** | 这本书**依据**什么写 | 世界观、人物小传、设定补丁、参考书 | 用户 | 按作用域过滤 + BM25 命中，预算内注入 |
| **技能包** | 这本书**怎么写** | SKILL.md 规范 + reference 分册 | 用户（外部包） | 索引常驻，正文按命中/自动加载展开 |
| 已确立事实 | 已经**写了**什么 | 从正文抽出的客观事实 | 引擎 | 每章装配 |

三者混用会出事：把设定当回忆复述进正文（读者看到没人推动的说明文），
或者把文风规范当剧情素材（示例人名跑进书里）。所以它们在代码里是三条独立的管线。

**外置大脑**是叠在这三条管线之上的第四层：它不另存资料，而是把知识库、事实/状态、
偏好、决策、会话归档、agent 经验映射成 `novel://` 分层上下文（L0/L1/L2 按需加载）。
设计、工具与验证见 `docs/EXTERNAL_BRAIN.md`。

---

## 一、知识库链路

```
导入/粘贴
   ↓  extract：txt/md/docx/epub/html → 纯文本（UTF-8 优先，GB18030 回落）
   ↓  chunk：标题感知切段 → 700 字装箱 → 180 字重叠
   ↓  store：text/k001.md 落盘 + index.json 记元信息（字数、块数、作用域、指纹）
   ↓  index：BM25 倒排，按 index.json 的 mtime 缓存，可随时重建
   ↓  scope：按当前章算 allowed 集合（global / volume / chapter / character）
   ↓  budget：常驻 45% + 检索命中，总量硬顶 560 token
   ↓  inject：加一句「这是依据，不是已发生的情节」，拼进 user 块
```

### 1.1 为什么不上向量检索

设定资料靠**专名精确命中**。「玄天宗」要命中玄天宗，不是命中语义相近的青云门。
中文 bigram + BM25 在专名上比 embedding 准，零依赖、可复现、毫秒级。
真需要语义时，应该在 BM25 候选集上做一次模型重排，而不是把整个库塞进向量空间。

### 1.2 作用域是一等公民

写第一卷时把第三卷的设定喂进去，等于提前剧透给自己，模型会开始"预告"没发生的事。

| scope | 生效条件 | 典型用途 |
|---|---|---|
| `global` | 永远 | 世界观、地理、货币 |
| `volume` | 当前章 `volume == scope_ref` | 本卷才登场的地图与势力 |
| `chapter` | 当前章 `id == scope_ref` | 这一章专用的道具清单 |
| `character` | `scope_ref` 出现在本章在场角色里 | 某个角色的小传 |

没有打开章节时只放行 `global`。宁可少喂，不要错喂。

### 1.3 文件是真相源，索引不落盘

```
<项目>/knowledge/
├─ index.json          元信息（可重建）
├─ text/k001.md        抽取后的纯文本（检索与预览都读它）
└─ originals/k001.docx  原始副本（≤16MB 才留，便于回溯"这份设定哪来的"）
```

倒排索引只在内存里，按 manifest 的 mtime 失效。删了不影响任何数据，
符合架构文档里「运行态可删可重建」的约定。

### 1.4 预算

| 项 | 默认 | 说明 |
|---|---|---|
| 总预算 | 560 token | 约占整个装配的 15% |
| 常驻（always） | ≤45% | 世界观铁律那种，每次都要在 |
| 检索命中 | 余额 | 每篇最多 2 段，避免一本书刷屏 |
| 前言 | 先扣 | 不扣的话「560 预算」实际会喂 620 |

`POST /v1/projects/{pid}/knowledge-block` 返回的就是**真正会喂进去的那段文本**，
与生成时调用的是同一个函数。前端「看装配效果」按钮直接展示它。

### 1.5 AI 写入（write_knowledge）

Agent 可以把整理好的设定沉淀进知识库，但有两条硬限制：

| 限制 | 原因 |
|---|---|
| 只能建/改 `source=agent` 的条目 | 知识库是「依据」。让模型改自己的依据，等于让它自己给自己发证据 |
| 永远只写当前项目 | 资料跟书走，串库会让 A 书的设定污染 B 书 |

- 用户手写/导入的条目：**直接拒绝**（不是等授权），并在回复里说明「另起一篇」。
- 内容与用户已有资料完全相同：不重复创建，也不谎报成功。
- 写入的条目在列表里标「AI 整理」，注入上下文时标题带「（AI 整理）」，模型自己也知道这是它写的。
- 更新自己的条目支持 `append` / `replace`，按标题或 `doc_id` 定位。

### 1.6 接口

| 方法 | 路径 | 用途 |
|---|---|---|
| GET | `/v1/projects/{pid}/knowledge` | 清单 + 统计 |
| POST | `/v1/projects/{pid}/knowledge` | 从文本新建 |
| POST | `/v1/projects/{pid}/knowledge/import` | 按路径批量导入 |
| GET/PUT/DELETE | `/v1/projects/{pid}/knowledge/{kid}` | 详情 / 改 / 删 |
| POST | `/v1/projects/{pid}/knowledge/search` | 检索测试（与生成同一检索器） |
| GET | `/v1/projects/{pid}/knowledge-block` | 装配预览（与生成同一装配器） |
| POST | `/v1/projects/{pid}/knowledge/rebuild` | 重算块数与指纹 |

Agent 侧另有 `list_knowledge` / `search_knowledge` / `read_knowledge` 三个只读工具。

---

## 二、技能包链路

```
目录 / .zip / 单文件
   ↓  find_root：逐层下钻找 SKILL.md（多层嵌套包是常态）
   ↓  parse：frontmatter 子集（key: value / 引号 / > 与 | 块标量 / 列表）
   ↓  guard：路径穿越、压缩比、单文件 6MB、总数 300 文件 / 32MB
   ↓  copy：原样落盘 <项目>/skills/<slug>/（reference/ 一并保留）
   ↓  三级披露
        ① 索引（name + description ≤260 字）→ 常驻 system
        ② 正文（SKILL.md，≤9000 字/个）→ auto_load 或指令命中时进 system
        ③ 附件（reference/*.md）→ 不预加载，Agent 用 read_skill_file 按需读
```

### 2.1 渐进披露的理由

把 662 行规范灌进每次请求，成本高且稀释当前章节的上下文；只给一句描述，
模型又不知道规范写了什么。所以：

- **索引必须常驻**——模型不知道有这份规范，就永远不会去读；
- **正文必须克制**——单技能上限 9000 字，总量 15000 字；
- **附件按需**——`reference/` 是技法手册，写具体场景（环境、对白、亲密戏）时才需要。

### 2.2 优先级

注入时固定带一段：

> 用户本次指令 > 技能规范 > 系统默认写作习惯。
> 例句只示范写法：不要照搬其中的人名、地名、设定与情节。

后半句不是客套：技能文件里的示例包含具体人物与情节，不写死约束，模型会把它们
当成"本书素材"写进正文。

### 2.3 开关语义

| 字段 | 关 | 开 |
|---|---|---|
| `enabled` | 索引与正文都不出现 | 参与检索与注入 |
| `auto_load` | 指令命中时才注入正文，平时只占一行索引 | 写正文时无条件整篇注入 |

`auto_load` 是唯一会显著增加成本的开关，UI 上直接标出「约 X 字 / 约 Y token 每次」。

### 2.4 接口

| 方法 | 路径 | 用途 |
|---|---|---|
| GET | `/v1/projects/{pid}/skills` | 清单 |
| POST | `/v1/projects/{pid}/skills/import` | 按路径或粘贴内容安装 |
| GET | `/v1/projects/{pid}/skills/{slug}` | frontmatter + 正文 + 文件树 |
| GET | `/v1/projects/{pid}/skills/{slug}/file?path=` | 读附件（越界拒绝） |
| PUT | `/v1/projects/{pid}/skills/{slug}` | 开关 |
| POST | `/v1/projects/{pid}/skills/{slug}/reload` | 重读 frontmatter |
| DELETE | `/v1/projects/{pid}/skills/{slug}` | 移除 |
| GET | `/v1/projects/{pid}/skills-preview` | 这次会加载什么 |

Agent 侧：`list_skills` / `load_skill` / `read_skill_file`。

---

## 三、注入位置

`project/context.py` 的装配顺序（L0→L8）：

```
L0 全书前提            L4 上一章结尾原文
L1 全书进展            L5 本章已有正文
L2 本卷 / 前情         L6 未回收伏笔
L3 在场角色 / 状态 / 事实  L7 知识库资料   ← 新增
                       L8 技能规范      ← 新增（system 末尾）
```

知识库放在「事实」之后、「最近章节」之前：它属于这一章的依据，但不是写作进度，
不该压住连续性信息。

---

## 四、界面位置：为什么是弹框

知识库与技能包**不是独立工作区**，是写这一章时临时要翻的东西。所以：

- 入口在编辑器顶栏（`知识库` / `技能包` 两个按钮），打开是覆盖编辑器的弹框；
- 关掉即回正文，章节、光标、生成状态都不受影响；
- 左侧导航只留有内容的四块（书库 / 写作 / 蓝图 / 模型），一致性 / 改编 / 配音 / 设置
  这些空占位页全部摘掉 —— 占着位置只会让人以为功能坏了。

弹框尺寸按屏宽算（`min(屏宽-56, 1180) × min(屏高-56, 780)`），小窗口下不会顶穿。

---

## 五、本机文件选择

Windows 上加 Flutter 插件要求开启「开发者模式」（symlink 支持），这台机器没开，
`file_picker` 会直接构建失败。所以选择框由引擎用 tkinter 拉原生对话框：

- `POST /v1/system/pick` → `{ok, paths, canceled, error}`
- 引擎在线程里跑一个短命子进程，不阻塞 HTTP 服务
- 失败时前端降级为手填路径，链路不会卡死

---

## 六、验证

```bash
# 单元测试（不依赖模型）
cd <repo>
engine/.venv/Scripts/python.exe -m unittest discover -s tests -p "test_*.py"

# 隔离实例（不要碰 8787 上正在用的引擎）
SNEVOL_HOME=./.runtime/kbtest engine/.venv/Scripts/python.exe -m snevol.main --port 8799 --token <DEV_TOKEN_PLACEHOLDER>
```

```python
# 实测脚本要点：本机有 http_proxy 时，httpx 必须 trust_env=False
# 否则 127.0.0.1 的请求会被代理吞掉，出现「同一路径一会儿 200 一会儿 404」
httpx.Client(base_url="http://127.0.0.1:8799", trust_env=False)
```

验收清单：

1. 导入 `novel-writing-skill.zip` → slug 正确、13 个文件齐全、正文 20695 字；
2. 建两篇资料（一篇 global、一篇 volume:3）→ 第一卷的装配结果里不出现第三卷资料；
3. 检索「掌门 玄微」→ 命中正确小节，出处为 `《玄天宗宗门志》·玄天宗 / 掌门`；
4. `knowledge-block` 的 token ≤ 560；
5. `skills-preview` 在关闭 auto_load 时只返回索引；打开后返回正文；
6. Agent 调 `read_skill_file` 读 `../../../project.json` → 「路径越界」。

---

## 七、未做（以及为什么）

| 未做 | 原因 |
|---|---|
| PDF 抽取 | 无依赖的 PDF 文本层解析不可靠；先明确报错，让用户转 docx/txt |
| 向量检索 | 见 1.1；专名场景 BM25 更准且零成本 |
| 知识库全局共享 | 资料跟书走。跨书复用先复制项目目录，不做隐式共享 |
| 技能包版本管理 | 重装即覆盖，保留开关状态；版本升级是下一阶段的事 |
| 技能市场 / 远程拉取 | 需要信任链与签名，不在本轮范围 |

---

## 八、大文本为什么不卡了（2026-11-15）

**症状**：在知识库里粘贴 ~600KB 的资料，界面直接冻住。

**先量了一次，别猜**（`engine_dart/tool/_kb_bench.dart`，隔离运行态）：

| 环节 | 600KB 实测 |
|---|---|
| `addDoc`（分块 + 落盘 + 版本链） | **126ms** |
| `listDocs` | 10ms |
| 首次检索（含建 BM25 索引） | 329ms |
| `updateDoc`（重新分块） | 133ms |

引擎根本来不及卡 —— 分块 376 块、`index.json` 只有 0.4KB（正文单独落 `text/k001.md`）。
**卡的是客户端**：22 万字整篇塞进一个 `TextField`，`EditableText` 每一帧都要
对全文做布局与光标运算；只读态一次性过 `MdText` 的正则与排版，同样会僵。
Debug 构建下这两处都还要再慢一档。

**改法**：正文改「分段编辑」，见 `app/lib/core/paged_edit.dart`。

- `splitPages()`：按 8000 字切，切点优先落空行/换行，**不切在代理对中间**
  （否则 emoji 会渲染成方块）。
- `CapPasteFormatter`：`TextInputFormatter`，在文本进入 `EditableText` **之前**
  拦截 —— 这是唯一能真正避免"先卡一次"的位置。整段交给回调拆页，
  编辑器只接过第一段。一次涌入 ≥2000 字才算"整篇粘贴"，正常输入不受影响。
- 详情页与新建页共用同一份实现；保存时 `pages.join()` 拼回全文
  （当前段的实时内容先写回，否则只存下第一段）。
- 只读态也只渲染**当前段**，配段导航条 `第 2 / 28 段 · 共 22.3 万字`。

**不变式**（`app/test/paged_edit_test.dart` 钉死 6 条）：
`splitPages(text).join() == text`，一个字符都不许丢；段尾不得是孤立高代理。

**边界**：段是**视图单位**，不是存储单位。落盘、分块、检索、版本链全都还在整篇上
—— 分段只影响编辑与渲染，不改变知识库的语义。
