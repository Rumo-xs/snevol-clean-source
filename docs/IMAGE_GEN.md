# 正文插图（生图能力）

给某段正文配一张插图：**选中文字 → 底部条里选模型 + 写要求 → 生图 → 标记回插**。
链路上没有任何"让 agent 绕一圈"的环节，理由见文末「为什么不是 agent 转一手」。

## 数据流

```
选中正文（EditableText.selection）
  ↓  RenderEditable.getBoxesForSelection 算矩形 → 自绘高亮（条抢焦点后系统不再画）
SelectionGenBar（app/lib/features/selection_gen_bar.dart，只管状态与高亮）
  ↓  Overlay 插入底部横条 GenBarPanel：已选 N 字 / 模型 / 要求 / 生图
  ↓  POST /v1/images/generate  {project_id, provider, model, prompt, size}
ImageGenService（engine_dart/lib/src/image_gen.dart）
  ↓  POST {base_url}/images/generations  →  data[0].url / b64_json
  ↓  下载 → <书>/images/.tmp-<ts>.png → BookAssets.addImage（唯一写 index.json 的入口）
  ↓  返回 {file: img001.png, markdown: "![ch002](images/img001.png)"}
正文里插一行 `![ch002](images/img001.png)`（可带排版参数，见下）
  ↓
InlineImageLayer（已有）就地渲染成图片条，能点开、能改排版
```

### 插图标记与排版

```
![标题|w=60|align=center](images/x.png)
      └ 40/60/80/100     └ left/center/right
```

界面上标记那一行会被一条**不透明图片条**盖住（缩略图 + 标题 + `60% · 居中` + 菜单），
高度≈行高，不压下一行。菜单能：查看大图、改宽度 4 档、改对齐 3 档、从正文移除。
标记文本本身仍留在 `.md` 里，导出与别的端不受影响。

**为什么不直接把图排进文字流**：正文是 `EditableText`，controller 是字符串，
不接受 `WidgetSpan`。真正的图文环绕需要换富文本内核，代价见
`docs/RICH_TEXT_ROADMAP.md`。

### Agent 的两个工具

- `illustration_ops`：`list / insert / layout / remove`，能列插图、把图片库里的一张
  插到某句话所在段之后（或章末）、改宽高对齐、从正文移除。
- `text_ops`：`stats / tight / indent / dedent`，字数段数统计、收紧空行、首行缩进。

实测：`dart run engine_dart/bin/illustration_ops_check.dart`（11/11 通过，真建书真改正文）。
界面与工具共用同一套标记语法，契约由 `app/test/inline_image_mark_test.dart` 钉死。

### 为什么是底部条，不是贴着选区的小浮窗

v1 做的是贴选区下方的浮窗，**第一次用就被否**：它压住正文相邻几行，
而且宽度按 `MediaQuery` 算、坐标按父容器算，两个口径不一致导致右端被裁。

v2 改成底部横条，但每个控件各自带边框，看着像几个零件拼在一起（用户："很割裂"）。

v3 是现在的**单一胶囊**：整条一个容器，内部只靠留白和一条 1px 竖线分区，
"已选 N 字"并进输入框的 placeholder，不再有悬空文本。

条必须放 Overlay：正文的 Stack 在 `SingleChildScrollView` 内部，
它的 `bottom` 指"全文末尾"而不是"屏幕底部"，放那里会滚到页面尽头。

### 鼠标拖选：不依赖框架手势

`EditableText` 自带的拖选走 Flutter 手势竞技场（与滚动容器等竞争），
在桌面端会出现"按下能落光标、拖动却不出选区"。v1/v2 一直在调这个竞技场
（`ScrollConfiguration` 排除 mouse、显式挂 `materialTextSelectionControls`），
**都没解决**。

v3 换成 `DragSelectLayer`（`app/lib/features/editor_drag_select.dart`）：

- `Listener` 观察指针，不消耗事件；
- 鼠标拖出 4px 而 `selection` 仍是塌缩光标时，自己算偏移并接管；
- 系统手势只要先选出东西就立即让路（`_systemWon`），不双写；
- 抬手时**再写一次**：这次按下在 `EditableText` 眼里仍是 tap，它会在
  `onSingleTapUp` 里把选区重置成光标；事件分发先子后父，父层最后执行能盖回去。

**踩的坑（花了两轮才找到）**：`RenderEditable.getPositionForPoint(Offset)`
收的是**全局坐标**，内部自己做 `globalToLocal`。我先前先转了一次，
坐标变负数被钳到 0 —— 拖一整段都只得到 `offset 0`，表现成"拖了没反应"。

回归测试：`app/test/editor_drag_select_test.dart`（拖出选区 + 单击只落光标）。
这两个测试**能跑出选区**，因为兜底层用 `Listener` 直接处理指针，
不依赖竞技场 —— 而裸 `EditableText` 在 `flutter_test` 里是测不出拖选的。

## 配置

设置 › 模型厂商里有**两家火山方舟**，区别只在 model id 与 base_url 的配套关系：

| 厂商 | base_url | model id 形态 | 规模 |
|---|---|---|---|
| 火山方舟 (Agent Plan) | `/api/plan/v3` | 无日期别名，如 `doubao-seedream-5-0-pro` | 22 个 |
| 火山方舟 (后付费) | `/api/v3` | 带日期版本，如 `doubao-seedream-5-0-pro-260628` | 41 个 |

**两套 model id 不通用，key 也不通用**：拿 Agent Plan key 打 `/api/v3` 会 401，
拿后付费 key 打 `/api/plan/v3` 同样 401。所以宁可分成两家，也不要做"自动挑一个"的黑魔法。

模型按 `caps` 分成 6 类，界面用分类条 + 分组头展示：

| 类别 | caps | Agent Plan（22） | 后付费（41） |
|---|---|---|---|
| 文本 | chat/long_form/json/tools/planning/reasoning/vision | 13 | 23 |
| 图片 | image | 2 | 6 |
| 视频 | video | 4 | 7 |
| 语音 | tts / asr | 2 | —（走独立服务） |
| 向量 | embedding | 1 | 2 |
| 3D | three_d | — | 3 |

分类由 **caps 推导**（`ModelInfo.kind`），不是读声明里的 `kind` 字段 ——
caps 是引擎真正用来筛模型的字段，两处口径不一致时以引擎那边为准。
`embedding` 模型也带 `vision`，所以判序必须先于 text。

`doubao-seedream-5.0-lite` **不存在**，会 404 `UnsupportedModel`。
文档示例里出现过这个名字，但套餐支持清单里没有 —— 以清单为准。

### Seedream 5.5 为什么不在 Agent Plan 里

官方 [Seedream 5.5 教程](https://console.volcengine.com/ark/region:cn-beijing/docs/seedream-5-5)
通篇只给 `https://ark.cn-beijing.volces.com/api/v3/images/generations`，
整页没有出现 `/api/plan`。实测矩阵（同一把 Agent Plan key）：

| 端点 | model | 结果 |
|---|---|---|
| `/api/v3/images/generations` | `doubao-seedream-5-5-261028` | **401 AuthenticationError**（key 与域名不配套） |
| `/api/plan/v3/images/generations` | `doubao-seedream-5-5-261028` | **404 UnsupportedModel**（套餐不含） |
| `/api/plan/v3/images/generations` | `doubao-seedream-5-5` / `doubao-seedream-5.5` | 同样 404 |

所以 5.5 只能走**后付费 key + `/api/v3`**。它已经配在「火山方舟 (后付费)」那家
（`doubao-seedream-5-5-261028`，图片类第一条）；那家没配 key 时不会出现在生图下拉里。
5.5 目前只有一个版本（没有 flash），Pro 版官方说"后续推出"。

### 实测（2026-11-15，Agent Plan key）

`python tests/image/probe_ark_models.py` 逐个发 `max_tokens=1` 的最小请求：

| 结果 | 模型 |
|---|---|
| **13/13 文本全部 OK** | 2.1-pro / 2.1-lite / 2.0-mini / evolving / deepseek-v4-pro / v4.1-flash / v4.1-flash-economy / v4-flash / kimi-k3.1-pro / k2.8-preview / kimi-k3 / glm-5.3 / glm-5.3-flash |
| 图片 | 5-0-pro 实测出图；5.0-flash 未单独测 |
| 视频 / 语音 / 向量 | **未逐条实测**（按秒/按张计费，不值当为了探活各发一次） |

所以「22 个模型可用」这个说法里，有硬证据的是 13 个文本 + 1 个生图；
剩下的按官方套餐清单抄录，未验证 —— 别把它当成已确认可用。

## 实测（隔离 home，`.runtime/imggen`）

《春秋风华录》ch002 开篇那段风雪宫城，`doubao-seedream-5-0-pro` / 2K / png：

| 项 | 值 |
|---|---|
| 耗时 | 49.1 s（另一轮 68.1 s，与服务器排队有关） |
| 计费 | 16,224 tokens |
| 出图 | 1664×2496（模型自选竖版）、7.86 MB |
| 落盘 | `<书>/images/img001.png` + `index.json` 一条（tags: ai/illustration） |
| 返回 | `![ch002](images/img001.png)` |

复现：`python tests/image/probe_image_gen.py --port 8796`（配合隔离引擎，
**不要指向真实 `project/`**，否则会把测试图写进你的书里）。

## 已知坑

1. **`HttpClient` 不能先 close 再下载**。初版 `finally { client.close() }` 之后才去下 url，
   报 `Bad state: Client is closed`。请求与下载必须在同一个 try 里。
2. **模型会自己编匾额文字**。prompt 只写"宫城雪夜"时它给了一块写着「乾元殿」的匾；
   要正确的字就得在 prompt 里明确写「匾额上是"北奴宫"三个字」。不写就等于让它自由发挥。
3. **一次 30–90 秒**。浮条自己挂进度并禁重复点击；这是慢请求，不是挂了。
4. 生图**不计入** `usage.jsonl` 的 token 账本（返回的 tokens 只在响应的 `usage` 里），
   图片和文本是两套计费口径，混记会让账本失真。

## 为什么不是 agent 转一手

浮条上模型是用户选的、要求是用户填的，agent 在中间没有决策空间，只剩转发 ——
而转发要多付一次 LLM 往返 + 一段上下文，换来的是模型可能改写用户选的模型。
所以 UI 直连；agent 那条路用另一条腿补上：`generate_illustration` 工具
（`tools.dart`）让它在对话里也能自己生图，两者共用同一个 `ImageGenService`。
