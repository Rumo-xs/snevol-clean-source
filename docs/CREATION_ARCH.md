# 创作架构：一个导演，两只手，一堆打杂的

> 2026-11-20。改三处：`tools.dart`（工具面）、`agent.dart`（工具面只算一次）、
> `http_api.dart`（按任务选面）、`prompts/zh/agent.json`（新增「二·B 两只手」）。
> 前情见 `docs/WRITE_PIPELINE.md`（把写作从对话里拿出来）与 `docs/PLOT_ENGINE.md`（剧情程式）。

## 结论

主 agent 的定位是**导演**，不是写手也不是编剧。它只该做三件事：
分派、给意图、验收。所以它的工具面收敛成三层：

| 层 | 工具 | 谁干 | 主 agent 给它什么 |
|---|---|---|---|
| **① 两只手** | `write_chapter` / `write_chapters` | 正文写作器：分段、逐字生成、润色、落库 | 一段 brief（场景/在场/推进/情绪/尺度/字数） |
| | `plan_plot` | 剧情生成器：卖点、对手塔、张力曲线、七环单元、摊章 beats | 排几章 |
| **② 打杂（只读）** | `get_setting` `list_outline` `read_chapter` `read_chapters` `digest_chapters` `search_text` `read_knowledge` `grep_knowledge` `list_skills` `read_skill` `recall` `plot_report` | 程序 / 主 agent 自己 | 关键词 |
| **③ 打杂（落库）** | `scaffold_book` `create_chapter` `set_chapter_plan` `rename_chapter` `renumber_chapters` `update_character` `add_debt` `resolve_debt` `remember_preference` `write_knowledge` `review_prose` `update_plan` | 主 agent 自己 | 结构决定 |

`review_prose` 归在落库层不是笔误：它是**验收环**，只读、不改正文，返回退稿单。
验收归导演本人在片场看监视器，不归写手。

## 一、为什么"两只手"要写进提示词，而不是只写在代码里

工具存在 ≠ 会用。旧提示词里 `write_chapter` 讲了 300 字怎么写 brief，
`plan_plot` 藏在第十七节；两者之间没有一句话说明**它们是什么关系**。
后果是可观察的：模型会在"剧情平"的时候自己去改 beat（其实该调 `plan_plot`），
或者在不满意的时候再 `read_chapter` 读一遍（其实回执里已经有字数与首尾）。

所以新增了「二·B」一节，并且只讲三件事：

1. **两只手分别管什么**（一张两行表）。
2. **三条边界**：字句不自己写、剧情不自己排、回执就是验收。
3. **按用户原话选**：写/续/改 → 写作器；平/没起伏/重排 → 剧情生成器；
   两个都要 → **先剧情后正文**（反过来排完程式，已写的章就对不上了）。

顺带划清一条容易混的界：`delegate` 派的 researcher / editor / continuity 是
**只读参谋**，不改正文、不排剧情，所以不算第三只手。它们是"问人"，不是"干活"。

## 二、工具面：42 个 spec → 34 个

`Tools.surfaceFor(instruction)` 返回本轮该给哪些工具：

| 情况 | 表面 | 依据 |
|---|---|---|
| 对话 / 结构 / 问询 | **导演面**：34 个 spec + 3 个内置（`update_plan` `delegate` `digest_chapters`）= 37 | 默认 |
| 写作意图（`write_pipeline` 装包了） | `writeRunTools`（17 个） | 已有逻辑，未改 |
| 字面命中专项词 | **全量**：42 个 spec + 3 个内置 = 45 | 见下 |
| `SNEVOL_TOOL_SURFACE=full` | 全量 | 逃生口 |

**摘掉的 8 个专项**：`tts_status` `tts_cast` `tts_synthesize` `tts_setup` `tts_export`
`generate_illustration` `illustration_ops` `text_ops`。

依据不是"我觉得没用"，是把 `sys.agent` 与 42 个工具名做了一次交叉比对：
**这 8 个在系统提示里一次都没出现过**。模型不知道什么时候该用它们，
留着只是每步多付一笔 schema，还给了它"我什么都能自己干"的错觉。

### 差点漏掉的两条腿（这条值得留着）

工具面里还有三个**不在 `specs` 里**的：`update_plan`（要带动态状态）、
`delegate`（并行参谋）、`digest_chapters`（批量摘要）。它们由 `agent.dart` 单独注入，
并且旧代码的条件是 **`toolNames == null` 才给后两个**。

于是第一版工具面一上线就出了个静默故障：只要传了工具面，`delegate` 和
`digest_chapters` 就消失 —— **不报错**，只是「并行参谋」和「批量摘要」两条腿没了，
agent 会退回一章一章地读，看起来只是"它今天很慢"。
`sys.agent` 第十二节整节的指导（"批量摘要走 digest_chapters""并行委派"）当场失效。

修法两处：导演面显式补进这三个名字；`agent.dart` 的三个内置 spec 改成**按名字判断**
而不是只认 `null`。并在两个测试里各钉了一条断言 —— 这类缺陷不会自己暴露，
只能靠断言。

**没有删。** 用户说「给第一章配音」时它们仍要能执行，所以做成按字面放开：
命中 配音/有声/音色/朗读/语音/合成/音频/听书 · 插图/插画/配图/画一张/立绘/封面图 ·
大小写/全角/半角/去空行/批量替换 → 退回全量。

> **误判方向必须是安全的那一边。** 漏判的代价只是让用户去面板里点一下；
> 误判（该给却没给）的代价是模型回一句「这个环境里很多工具不可用」——
> 那比多花 token 糟得多。所以词表只往宽了写，不往准了抠。

### 实测（`bin/surface_test.dart`，30 例）

```
schema：全量 18362 字符 → 导演面 13688 字符（省 25.5%）
```

**账要算全**：同一轮里系统提示长了两节（二·B 与第十七节剧情程式），
`sys.agent` 6879 → 8685 字符（+1806）；工具面减 4674。**净 −2868 字符/步**。
不是"省了一大笔"，是"把 token 从模型不看的 schema 挪到了它真要看的规矩上"。

25.5% 听起来不多，但工具面是**每一步都要重发**的东西：
一次 20 步的任务，省的是 20 × 约 1.5k token ≈ 3 万输入 token，
而且省下的不是钱，是模型每步要读的噪声。

## 三、顺手修掉的一个真缺陷

`agent.dart` 主路径按 `toolNames` 过滤工具，但**换通道重试那条**直接把
`tools.schemaList` 全量塞进去 —— 同一次对话里工具面会**中途从 37 跳到 45**：
token 突然涨一截（约 +5k 字符），模型重新看到一堆刚才没有的工具，开始乱调。

现在把工具面在 `while (true)` 之前**只算一次**（`toolSchemas`），两条路径共用。
这样"这一轮能用什么"从一开始就是定值，不会因为上游 429/通道拦截而变。

## 四、复跑

```bash
cd engine_dart
dart run bin/surface_test.dart                 # 30 例：面归属、命中放开、子集关系
SURFACE_V=1 dart run bin/surface_test.dart     # 附带 schema 字符对比
dart run bin/plot_test.dart                    # 45 例：剧情闸门与接线
dart run bin/writeflow_test.dart               # 131 例：写作链路回归
```

## 五、还没做

1. **专项工具是否真的可以彻底移出主 agent**：前端面板是否已经能独立触发
   TTS / 插画，没有逐条验证。现在只是"默认不给、命中就给"，保守但安全。
2. **`writeRunTools` 与导演面的关系**：写作路径仍有自己那份 17 个（含 `scaffold_book`
   等结构工具），两个面有交集但不完全一致。要合并得先确认写作路径不需要
   `create_chapter`（空书时才加，逻辑已经条件化了）。
3. **按任务给面还是按步给面**：现在是"一轮一个面"。长任务中途改主意
   （先问剧情、后要配音）不会换面，只能下一轮再说。要做需要中途重算工具面 ——
   收益不明确，先不做。
4. **测量"面变小之后模型是否更少跑偏"**：现在只有字符数，没有行为指标
   （工具调用数 / 步数）。要测需要同题对照跑，成本较高。
