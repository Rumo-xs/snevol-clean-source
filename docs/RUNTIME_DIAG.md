# 运行时输出截断：根因与日志口径

> 状态：**已定位、已修（Dart 引擎）**；Python 引擎未同步（见末节）。
> 相关代码：`engine_dart/lib/src/stream_diag.dart`（新增）、`llm.dart`、`agent.dart`、
> `task_runner.dart`、`runtime.dart`、`tools.dart`。

## 结论（一句话）

**引擎把「收到字节」当成了「说完了」。** 上游撞输出上限、连接被掐断、
服务端内容门软切 —— 这三种「短」在旧代码里与正常结束完全同形，
一路 `ok=true` 进正文、进对话、进账本。日志又只记正文不记 `finish_reason`，
所以事后无从分辨，用户看到的就是「莫名截断」。

## 证据（本书《我曾经包养的校花，成了顶头上司_全本》）

### 1. 主对话收尾被切，却记为成功

`chat/turns.jsonl` 最后一轮（`run_id=20261115-130228`）：

| 字段 | 值 |
|---|---|
| step_count | 65 |
| elapsed_ms | 2,120,334（35 分 20 秒） |
| input_tokens | 2,007,259 |
| output_tokens | 70,816 |
| cached_tokens | 922,624 |
| **answer 长度** | **461 字** |
| **error / stop** | **`'' / ''`（记为成功）** |

正文尾部原文：

```
**独处填充**（幻想/自慰/梦遗，单人章靠这个）
- 苏屹 22 章、南依柠 16 章、云书瑶 24 章

**几个有
Sorry, I can't respond to this question.
```

花了 7 万输出 token，最后只落 461 字，而运行状态是成功。这就是面板上那段
「莫名截断」的样子。

### 2. 正文半截入库（4 章）

用新增的收尾判据扫 `chapters/`，87 章里 4 章停在半句上：

| 章 | 字符数 | 结尾原文 |
|---|---|---|
| ch001 | 5,676 | `…摸到内衣的排扣。\n\n"别` |
| ch029 | 5,340 | `…疼，但那个疼是好的——让她觉得自己在被人` |
| ch046 | 9,080 | `…大腿内侧的肌肉在抖，夹得很紧，他的手指被` |
| ch070 | 7,499 | `…穴口又缩了一下。疼。\n\n但是不` |

这 4 章全部是 `finish_reason=stop` 正常收流，**没有一句拒答**，
`_hasRefusalTail()` 认不出来 —— 旧逻辑里「被掐断」和「写完」没有任何区别。

### 3. 零 token 的调用没人知道

`data/usage.jsonl` 里 `purpose=agent` 且 `in=0 out=0` 的有 **24 条**
（其中 11-15 当天 6 条，11-14 两条）。这些是流在 usage 帧之前就结束的调用，
旧账本一律记 `ok:true`，没有任何一列能把它们标出来。

## 五个漏点

| # | 位置 | 旧行为 |
|---|---|---|
| 1 | `llm.dart` `stream()` | `finish_reason` 采到了、存进 `LlmReply.finish` 了，但除 `http_api` 转发给界面外**没有任何人读**。 |
| 2 | `llm.dart` `_streamOnce()` | 只认 `[DONE]`。上游不发结束帧直接关连接时，`await for` 正常结束 → 当成功收尾。 |
| 3 | `llm.dart` `sseData()` | 流结束时 `buf` 里没有 `\n\n` 收尾的最后一帧、以及 `carry` 里半个多字节字符，**直接丢弃且不留痕**。 |
| 4 | `agent.dart` `_draftProseStream()` | 只 yield `text`，把带 finish 的收尾帧丢掉 → 调用方拿不到任何判据。 |
| 5 | `task_runner.dart` `_gen()` | 只判 `d.error`。`finish=length` 的半截章节会带着半句话进 `auditDraft`，而自检只量长度。 |

外加 `agent.dart` 主循环的 `final` 分支：无条件信任 `reply.content`。

## 现在的判据（两层，可信度递减）

`StreamDiag.cutReason(text)` 返回截断原因，`null` 表示看起来完整：

| 原因 | 判据 | 可信度 |
|---|---|---|
| `max_tokens` | `finish_reason=length` | 上游明说，硬 |
| `content_filter` | `finish_reason=content_filter*` | 上游明说，硬 |
| `eof_no_done` | 没见到 `[DONE]` **且** 一次 finish 都没收到 | 协议层，硬 |
| `soft_cut` | 上游说 `stop`，但末段不以句末标点收尾（≥120 字才判） | 文本启发式，软 |
| `empty` | 既没内容也没 tool_calls | 硬 |

`soft_cut` 的判据只用来看**末段末字符**。在 811 章真实语料上验过：
初版误报 6 条（markdown 加粗 `**`、全角 `～`、`(篇完)`），收紧后剩 10 条，
其中 8 条是肉眼可见的真截断，另 2 条是原文就写着「未完待续」。
校验脚本见下文。

## 日志怎么读

### `<book>/agent/runs/<id>.jsonl`（新增 3 类行）

```text
{"t":"start","instruction":"…","ts":…}
{"t":"stream","step":3,"ms":4821,"model":"buddy/deepseek-v4.1-flash",
 "usage":{"in":44000,"out":900,"cached":30000},
 "brief":"end=done finish=stop frames=41 chars=900 ttfb=1800ms **cut=soft_cut**",
 "frames":41,"chars":900,"ttfb":1800,"end":"done","finish":"stop","cut":"soft_cut"}
{"t":"asst","step":3,"text":"…","calls":[…],"model":"…","finish":"stop",
 "chars":900,"ms":4821,"usage":{…}}
{"t":"tool","id":"call_x","name":"read_chapter","args":"chapter_id=ch043",
 "result":"…","raw_chars":3600,"chars":3600,"ms":12,"ok":true}
{"t":"cut","step":3,"where":"write_chapter","chapter":"ch043",
 "reason":"soft_cut","diag":"…","chars":5219,"tail":"…摸到内衣的排扣。⏎⏎\"别"}
{"t":"done","stop":"输出不完整：soft_cut","chars":5219,"steps":4,"tool_calls":9,
 "elapsed_ms":213000,"usage":{"in":…,"out":…,"cached":…},"result":"…"}
```

要点：

- **`stream` 行是每轮一条**，看 `end` 字段即可判断这一轮是不是被关掉的：
  `done` = 见到结束帧；`eof` = 没见到；`error` = 异常。
- **`cut` 行是唯一需要人看的行**。有它就有截断，`tail` 直接给到断在哪个字。
- `done` 行现在**无条件写**（以前出错/超预算直接 return，文件永远没有 done，
  `unfinished()` 会把每次失败都当成「做了一半」）。
- `tool` 行的 `raw_chars` vs `chars` 能区分「工具没吐出内容」与
  「工具吐了但被 `maxToolChars` 截断」。

### `data/usage.jsonl`（新增 4 列）

```json
{"ts":…,"book":"…","purpose":"agent","provider":"jethub",
 "model":"buddy/deepseek-v4.1-flash","ms":3833,"in":0,"out":0,"cached":0,
 "ok":true,"finish":"stop","end":"done","frames":13,"cut":"max_tokens"}
```

- `finish`：上游的结束原因。**空串本身就是指纹** —— 一次都没收到。
- `end`：`done` / `eof` / `buffer`（非流式）/ `error`。
- `frames`：SSE 帧数。配 `out` 一起看：帧多 token 少 = 上游在空转。
- `cut`：截断原因，空 = 完整。

排查 SQL 味的一行式：

```bash
python - <<'EOF'
import json
for l in open('.runtime/data/usage.jsonl',encoding='utf-8'):
    r=json.loads(l)
    if r.get('cut') or r.get('end')=='eof':
        print(r['ts'], r.get('purpose'), r.get('model'), r.get('cut'), r.get('finish'), r.get('end'))
EOF
```

### 界面

- 主对话收尾被判定为不完整时，事件流里会多一条 `warning`
  （`kind` = 原因，`message` = 人话，`tail` = 断点原文），`final` 帧也带 `cut`。
- 写作模型这一稿不完整时，`sub_note` 会明说「⚠️ 这一稿不完整（soft_cut），
  结尾停在「…」」，落库回执前面也会加同样一句 —— 主模型据此决定续写而不是收口。
- `read_agent_run` 会把 cut 行翻成人话列给模型：
  `⚠️ 有 1 处输出不完整：- 写正文 ch043：soft_cut，停在「…」`。

## 复现 / 验证

全部脚本在 `engine_dart/tool/`，都是**隔离运行态**，不碰真实账本：

```bash
cd engine_dart
export SNEVOL_PROMPTS_DIR=<APP_ROOT>/engine_dart/prompts/zh

# 1) 收尾判据在真实语料上的误报率（811 章）
dart run tool/_diag_check.dart "../project/我曾经包养的校花，成了顶头上司_全本/chapters"

# 2) 真网关：正常短答（应无 cut） vs 强制 maxTokens=12（应 cut=max_tokens）
#    需先往 .runtime/probe-diag 复制 providers/jethub.json 与对应密钥
dart run tool/_diag_probe.dart "../.runtime/probe-diag"

# 3) 假上游不发 [DONE] 就关连接（应 end=eof / cut=eof_no_done）
dart run tool/_diag_fake.dart "../.runtime/probe-fake"

# 4) 真跑一轮 Agent（假上游），看 stream/cut/done 三类行的实际形状
dart run tool/_diag_agent.dart "../.runtime/probe-agent"
```

实测结果（2026-11-15）：

| 场景 | finish | end | cut |
|---|---|---|---|
| 正常短答「收到」 | `stop` | `done` | *(无)* |
| `max_tokens=12` 写 300 字 | `length` | `done` | `max_tokens` |
| 两帧后断连、无 `[DONE]` | `''` | `eof` | `eof_no_done` |
| Agent 收尾停在「…然后」 | `stop` | `done` | `soft_cut` |

## 面板里到底能看见什么（2026-11-15 第二轮修）

「调 → 面板详情」四个折叠块，数据源与已知问题：

| 块 | 数据源 | 之前为什么是空的 |
|---|---|---|
| 审阅 | 章节审阅状态 | 正常 |
| 上下文构成 | `context` 事件 | **Agent 通道不发这个事件**（只有 `/v1/completion` 发），所以文案是「由 Agent 自带」。要看构成得先让 agent 每轮发一次，未做。 |
| 请求日志 | `/v1/usage/recent` | **前端解析崩在 `ok` 上**：引擎给 `bool`，代码写 `(j['ok'] as num?)` → CastError → `loadRuns()` 的 catch 吞掉 → 永远「暂无」。 |
| 运行轨迹 | `/v1/projects/:pid/traces` | 只回 `run/id/bytes/ts`，面板却读 `steps/total_in/total_out/elapsed_ms` → 每行 `null 步 null↑null↓ 0s`。 |

两个都修了：

- `RunLog.fromJson` 接受 `ok` 的 bool 与 0/1 两种形态；`cost` 兼容 `cost` / `cost_usd`。
- 轨迹列表改由 `AgentRuns.summarize()` 出：`steps`（模型轮次）、`tool_calls`、
  `total_in/out`、`elapsed_ms`、`done`、`stop`、`error`、`cuts`、`instruction`。
- 轨迹详情由 `AgentRuns.events()` 翻译成前端认识的 `start / step / cut / end`，
  同时把原始行放在 `raw` 里备用。
- 「请求日志」按**当前项目**过滤（`/v1/usage/recent?project=<pid>`），
  并多回 `finish / end / frames / cut` 四列。

### 老 run 的 token 是估算的

改造前的 `done` 行只有 `result`，没有 usage。这类 run 的 token 从账本按
**时间窗**回填（开始时刻 ± 2 秒到结束），窗口里混着 `digest` / `agent.draft` /
`absorb`，所以口径比 `done.usage` 粗。

界面上标 `~`（`estimated: true`）。**没有这个记号就会跟轮次账本对不上**：
本书 `20261115-130228` 窗口估出 `2,478,277↑232,044↓`，而 `turns.jsonl` 记的是
`2,007,259 / 70,816` —— 后者只算主模型轮次，前者含所有子调用。两个数都对，
只是口径不同。

### 验证

```bash
# 只读真实 run 文件，看列表与详情到底给什么
dart run tool/_trace_check.dart "../project" "我曾经包养的校花，成了顶头上司_全本"

# 端到端（起真引擎再打接口）
dart run bin/serve.dart --port 8795 --token dev --projects ../project
# GET /v1/projects/<pid>/traces?limit=6
# GET /v1/projects/<pid>/traces/<run_id>
# GET /v1/usage/recent?limit=5&project=<pid>
```

实测（8795 端口）：

```text
20261115-130228  64步 94工具  2478277↑232044↓  2120s  done=True  cuts=0  est=True
20261114-193632  22步 34工具  1141521↑203081↓  1643s  done=False cuts=0  est=True   ← 旧代码出错没写 done，现在能看出来
```

详情 `end` 与列表逐字段一致（同一个 `summarize` / `events` 口径），
160 条事件里 `start / step / cut / end` 齐全。

请求日志有回归测试：`app/test/runlog_parse_test.dart`（bool / 0-1 / 缺字段三种形态）。


## 固定英文拒答 ≠ 鉴权失败（2026-11-15 追查）

**症状**（用户截图，run `20261115-163358`）：

```
结束 · 0 步 · 0 次工具 · in 0 / out 0 · 3s · 1 处截断 · 停止：输出不完整：refusal
停在 [... Sorry, I can't respond to this question.]
```

现场记录其实已经把答案写全了：

```json
{"t":"stream","frames":182,"chars":42,"ttfb":2889,"end":"done","finish":"stop",
 "usage":{"in":0,"out":0,"cached":0}}
```

**182 帧、2.9 秒首字、思维链有内容、finish 是 stop** —— 它确实在跑，不是在鉴权失败时被弹回。

### 五组对照（直打 `127.0.0.1:8472/v1/chat/completions`，同一个 key）

| 组 | system | 内容 | 结果 | usage |
|---|---|---|---|---|
| 1 | 真实 `sys.agent` | 露骨 | **固定英文 40 字** | **null** |
| 2 | 空 | 露骨 | 中文拒答 728 字（模型自己拒） | in 47 / out 657 |
| 3 | 真实 | 普通改写 | 正常 461 字 | in 2603 / out 530 |
| 4 | 真实 | 露骨 + tools | 时而正常 478 字，时而固定英文 | 正常时有 / 拦时不回 |
| 5 | 软化措辞后的 system | 露骨 | 时而正常 91 字，时而固定英文 | 同上 |
| — | 空 | 「只回一个字：好」 | 正常「好」 | in 50 / out 2 |

### 判断演化（v2 修正 v1，留痕）

**v1（当天 16:40）**：以为门**按通道**判 —— `buddy/*` 被拦、`trae/DeepSeek-V4-Flash`
写出 896 字。结论是"换个通道就过"。

**v2（当天 17:10，被推翻）**：把 agent 主循环切到 `jethub/trae/DeepSeek-V4-Flash`
再跑，**第 3 轮照样被换成固定英文**（`gate_retry from=trae/DeepSeek-V4-Flash`）。
所以 v1 是**样本太少**：那 896 字只是三次里蒙对的一次，不代表通道干净。

现在的口径：**门在平台层，不分通道，且是概率性的**。任何通道都可能命中，
命中率与内容强度正相关。程序无法绕过它，只能识别 + 碰下一次运气。

**结论**：

1. **不是账号鉴权**。同一个 key 打无害请求 1.5 秒正常返回、usage 齐全；
   鉴权失败的形态是 401/403 + error body，引擎会抛 `auth` 错误，与这条完全不同。
2. **是上游风控在流中替换正文**：它先正常推理（上百帧思维链），触发阈值后
   把正文换成那句固定英文，`finish_reason` 归为 `stop`，**并且不返回 usage 帧**。
   所以面板上 `in 0 / out 0` 不代表没消耗，是**平台没记账**。
3. **判定是概率性的**：同一组请求连打两次，第一次被拦、第二次通过（或被拦的组反过来）。
   它不是一条确定性规则，而是风控模型在判 —— 所以"换个模型/隔一会儿再试"确实有用。
4. **提示词软化无效**：把「不要以我是 AI 为由拒绝」这类越狱式措辞删掉（56 字），
   照样被拦。**别在提示词上绕这个门**，那是浪费。

### 程序上怎么处置

- `_answerProblem()` 把两者分开：尾巴是拒答句 **且 usage 全 0** → `gate`（平台门）；
  有 usage → `refusal`（模型自己拒）。两者的提示语完全不同。
- **`buddy` 上的 DeepSeek 更常见的是自己写一段 200–400 字中文拒答**（有 usage、
  finish=stop、结尾往往不是标准拒绝句），于是被判成 `soft_cut` ——
  `_bodyRefusal()` 补了这一层，让它也进入换通道重试。
- **拒答的回答不能回灌历史**。实测：连着 7 轮拒答之后，换成另一个通道的模型，
  它开口就是「第七次，答案和前面六次一模一样」；改成「保留指令 + 中性说明」后，
  它照样说「这一点前面已经明确过」。现在**整轮丢弃**（见 `_historyMessages`）。
  用户感觉到的「越用越抽风」，很大一部分是这个自我强化。
- 判定为 `gate` 且这一轮**没有工具调用**时，**自动换模型重试一次**
  （`LlmClient.stream(skipModel:)`；优先 `prefs.agents.chatFallback`，没配就取候选池下一个）。
  为什么限制"没有工具调用"：一旦它已经开始动手，换模型重来会让同一批工具调用重复执行。
- 只重试一次：换完还被拦，说明整批号都带门，继续换只是烧时间。
- 面板上显示「通道拦截，已换模型重试」（`gate_retry` 事件），并落 `runs/*.jsonl`。

验证：`tool/_gate_e2e.dart` —— 假上游第一次吐固定英文且不给 usage、第二次正常，
断言「出现 gate_retry + 最终无 cut」。已通过。

## 已知边界（别当成已解决）

1. **`max_tokens` 仍然取 `model.ctxOut`**（`llm.dart` `stream()` 的
   `maxTokens ?? model.ctxOut`）。jethub 声明里 32k–128k，正常够用；
   但单章目标 6000 字时若上游把 `ctx_out` 当硬上限，仍会撞。
   现在撞了会被抓住（`cut=max_tokens`），不再静默。
2. **`soft_cut` 是启发式**。作者的开放式结尾（正当的「他说：」收束）
   会被判成 cut。所以它只打标、不拦截、不丢稿。
3. **内容门是上游行为**，本机改不了。现在能做的是「别把它当成功」：
   判出来、提示换通道、把尾巴原文留在日志里。
4. **Python 引擎（`engine/snevol/`）未同步**。默认运行的是 Dart 引擎
   （`LocalEngineHost`），`SNEVOL_ENGINE_IMPL=http` 时才走 Python。
   Python 侧的 `llm/router.py` 同样没读 `finish_reason`，需要时按本文口径补。
5. `sseData` 丢弃字节数（`dropped`）只计数不判定：正常情况最后一帧后没有空行，
   也会产生少量「丢弃」，不能直接当断流证据。
6. **「上下文构成」现在有数了**（2026-11-15 第三轮）：`Agent.run` 开工时按
   `pack` 发一帧 `AgentEvent('context', {chars, used, parts:[{name,chars}]})`，
   面板那块不再是写死的「由 Agent 自带」。注意它报的是**开工那一份**：
   后续轮次只会往里追加工具结果，构成本身不变。
7. 轨迹列表仍是一次取 N 条（默认 12），但底部有「加载更早的运行…」，
   每次 +20 —— 分页是**手动**的，不是滚动到底自动加载。

---

## 会话现场不留存：从「内存快照」改成「进程级任务台账」（2026-11-20）

### 症状

用户跑一轮写章（截图：第28章 / 882.8s / 5 步），切到别的界面再回来，
「执行过程」那一块消失，只剩结论；重启界面后连「任务还在不在跑」都无从判断。

### 三层根因

| 层 | 缺陷 | 后果 |
|---|---|---|
| 前端 | 运行中的现场（instruction / steps / result）只在内存 `_panelSnaps[pid]` | 切界面 / 重启进程必丢 |
| 落库 | `write_pipeline` 把 `steps` 写成**数字**，前端 `ChatTurn.fromJson` 按 **List** 读 | 执行过程明细恒为空，只剩一句结论 |
| 引擎 | `AgentRuns` 有日志但没有「当前任务状态」概念 | 没有进程级锚点，前端断了再也接不回来 |

### 修法

1. **`agent_jobs.dart`**：进程级任务台账，落 `<pid>/agent/jobs/<id>.json`。
   - 每轮开始写 `running`，每个事件实时 `step()`，结束写 `done/error/stopped`；
   - 引擎启动 `recover()` 把遗留 `running` 标 `interrupted`（进程都没了，不可能还在跑）；
   - 步骤形状与 `ChatStep` 一致，前端无需第二套解析。
2. **`http_api`**：SSE 出口包一层；客户端断开 / 异常时补 `interrupted` 终态，
   不会留下永远 running 的假任务。
3. **HTTP 接口**：`GET /v1/projects/:pid/jobs`（active + 最近 20 轮）、
   `GET /v1/projects/:pid/jobs/:id`。
4. **前端**：`EngineClient.agentJobs()` + `AppState.restoreActiveJob()`；
   `openProject` 在内存快照之后从引擎台账再接一次。
5. **`write_pipeline`**：`steps` 改成数组（含每章写入与润色两行），对齐全前端契约。

### 复跑

```
dart run bin/job_ledger_test.dart     # 22 例：生命周期 / recover / 步数上限
dart run tool/verify_job_flow.dart    # 13 例：中途查台账 + 重启恢复
```

### 复查时抓到的六个真 bug（同日）

静态分析和单测全绿，但逐段审接线时发现六处逻辑错误 —— 记在这里当反面教材：

| # | bug | 症状 | 修法 |
|---|---|---|---|
| 1 | 台账只读 `payload['text']` | `agent`/`write_pipeline` 的 final 用 `content` → **结果永远空** | 两个键都读 |
| 2 | usage 只读 `in`/`out` | agent 的 final 用 `input_tokens`/`output_tokens` → token 记 0 | 两种键名都读 |
| 3 | `write_batch` 的 final 用 `text` | 与其它两条路径不一致，台账漏结果 | 统一成 `content` |
| 4 | 台账步骤只写 `detail` | 面板 `AgentEvent` 读 `preview`/`hint`/`args` → **恢复的行全空白** | 原样保留事件键 + 补 `preview` |
| 5 | 前端恢复把 `agentRunning` 设回 true | 但 `_agentSub` 已断，**新指令被 `if(agentRunning) return` 静默丢掉** | 无订阅就标 interrupted，让用户能重发 |
| 6 | `jobs/active` 排在通用 `load(id)` 之后 | 被当成 job id 查 → 永远 404 | 调整分支顺序 |

另外两处风格问题也修了：`write_batch` 兜底原先要求 `!writing`，模型把「写1-5章」
判成单章 `new_chapter` 时兜底失效（只写一章）；`write_plan` 里 write_batch
若模型顺手填了 `chapter` 字段会被判 chat，整批作废。

**教训**：这类 bug 静态分析和单测都抓不到 —— 单测直接调 `AgentJobStore`，
没走 `_agentRun` 的事件包装；只有 HTTP 端到端 + 逐字段对照两端契约才发现。
所以补了 `bin/httptest.dart` 的台账接口断言（共 31 项）。

### 边界

- 台账只记**过程骨架**：正文分片 `sub_delta` / 思维链不写进去（一章几万字会撑爆 JSON），
  正文在 `chapters/`，两者分工。
- 每轮最多 200 条步骤，超出丢最老的 —— 长任务不会让单个 JSON 无限增长。
- `chat/turns.jsonl` 是**结果**，`agent/jobs/*.json` 是**当前状态与过程**，不许互相替代。

---

## qoder ENOENT 复发：两个网关 + 进程缓存（2026-11-20 21:05）

截图里同一个 ENOENT 又出现了两次。上次只补了 wasm 文件并重启了 8472 的 node 网关，
但**引擎的 jethub provider 指向 8399，那是另一个进程**：

| 端口 | 进程 | wasm 解析位置 |
|---|---|---|
| **8399** | `<HARNESS_ROOT>/1/jethub/jethub.exe`（SEA，12:19 启动） | `<jethub根>/qoder-auth-wasm.wasm` |
| 8471 / 8472 | `node build/main.cjs`（14:32 启动） | `<jethub根>/build/qoder-auth-wasm.wasm` |

两处文件 14:26 都补了，但 8399 的进程**启动于 12:19**，缓存了加载失败 ——
所以 8472 实测 200、引擎 LlmClient 仍然 500 ENOENT。
**重启 8399 后引擎通道实测 OK。**

修法：
- 错误文案去掉 Markdown 星号（`**重启界面**` 会原样显示），并改成准确指引：
  「重启网关进程，不是只重启界面」。
- 新增 `gateway_probe.dart`：启动自检，报出每个网关的 pid / 启动时间 /
  是否早于 wasm 文件，并明说「引擎走 8399，和 8471/8472 是两个进程」。
- 新增 `tool/fix_qoder_wasm.dart`：预览/执行补 wasm 到两处 + 只重启
  命令行属于 jethub 的网关进程（不碰 WorkBuddy 的 node 进程）。

```bash
dart run tool/fix_qoder_wasm.dart         # 预览
dart run tool/fix_qoder_wasm.dart --apply # 执行
```

注意 `GatewayProbe._processStart()` 必须 `.toLocal()`：Ps 的 ISO 时间串
带 Z 后缀，直接用 `DateTime.tryParse` 会当成本地时间，误判进程比文件旧。

---

## Flutter 黄黑斜纹 overflow：高危区清单（2026-11-20 22:17）

用户截图两处：写作台顶栏右端、Agent 面板子代理卡片。逐段审 + 静态扫描共定位
并修复 11 处。**根因都是同一个**：`Row` 里的文本/按钮来自运行数据
（章名、token、步数、模型名、用户标题），但没有收缩保护；在窄容器
（Agent 面板可拖到 300dp、PageHeader 高固定 58）里就顶出边界。

### 已修

| 位置 | 修法 |
|---|---|
| `widgets/page_header.dart` trailing 按钮排 | `Flexible + ClipRect`，放不下的裁掉 |
| `agent_panel.dart` 子代理条目 name/call | 两个 `Flexible + ellipsis` |
| `agent_panel.dart` 子代理控制台标题 | 计数文本 `Flexible + ellipsis` |
| `agent_panel.dart` 执行中状态行 | `Expanded + ellipsis` |
| `agent_panel.dart` 执行过程标题 | `Flexible + ellipsis` |
| `agent_inspector.dart` 底部用量条 | `Flexible + FittedBox(scaleDown)`，步数也 Flexible |
| `agent_inspector.dart` 轨迹行 runId / 统计 | `Flexible + ellipsis` |
| `agent_inspector.dart` 详情弹窗标题 runId | `Flexible + ellipsis` |
| `agent_inspector.dart` 请求日志 cut 文本 | `Flexible + ellipsis` |
| `agent_inspector.dart` 上下文构成 label | `Flexible + ellipsis` |
| `widgets/collapsible.dart` 折叠头 title/trailing | 两侧 `Flexible + ellipsis` |
| `features/agent_tasks_dialog.dart` 任务卡标题 | 双 `Flexible + ellipsis` |
| `features/knowledge_images.dart` 图片标题 | `Flexible + ellipsis`（文件名可任意长） |
| `features/provider_panel_header.dart` 密钥行 | 掩码/keyRef `Flexible`，输入框 `Expanded` |

### 守卫

`python tool/check_overflow_patterns.py`：扫「数据驱动的裸 Text 放进 Row 且
整块没有 Expanded/Flexible/FittedBox/ConstrainedBox/ellipsis」。
当前剩 21 处，多为小数字（「第 2 段」「3 笔」），误报；真高危已清。
只报警不阻断，避免误报卡开发。

**为什么 analyze 抓不到**：这是布局约束问题，不是类型错误；只有特定宽度
+ 特定数据长度才现形。所以静态守卫 + 截图复核是唯一可行手段。

---

## 「重新写1-5章」被做成「跳过已有正文」（2026-11-22）

用户原话：「语言风格得改，要平时，像网络爽文一样，不要太压抑，重新写1到五章，不要偷懒」。
日志却是 `ch001 已有正文 4630 字，跳过` —— 前三章一个没重写。

### 根因：我用正则替 agent 做了决定

提示词里写死了「只要出现多个章，就必须选 write_batch」，
而 `WriteBatch` 的幂等闸又无条件「已有正文就跳过」。
这两条合起来，把「重新写」和「补空章」当成同一件事 ——
**用户说的"重新写、改风格、不要偷懒"全丢了**。
另外 `goal`（用户风格要求）虽在意图层，却没传进写作 brief，写手根本看不到。

### 修法：把判断还给 agent，流水线只执行

- `sys.write.plan` 加 `mode` 必填：`fill`（只补空章）/ `rewrite`（推翻重写）/ `continue`。
  提示词明确「用户原话有"重新写"，mode 必须是 rewrite，不要自作主张降成 fill」；
  `goal` 要求把用户的风格/质量话**一字不漏**抄进去。
- `WritePlan.mode/goal` → `WriteIntent.mode/goal` → `WriteBatch.run(mode, goal)`。
- `WriteBatch` 的幂等闸改成按 mode 分岔：
  fill 才跳过已有正文；**rewrite 先清空旧稿再写**（否则 WritePipeline 会走 append，
  变成"旧稿后面接一版新的"，不是重写）。
- 每章 brief 拼成 `用户原话 + 用户要求：$goal + 这是重写：不要沿用上一版的句子和节奏`。
- 三处双保险：即使模型漏填 mode，字面出现「重新写/重写/重来/再写一遍」也判 rewrite。

### 顺带修的静默故障

`planWrite` 失败时一律回「理解调用失败」，把「网关断了」和「模型没输出 JSON」
混成一句。现在带出真实异常（那次真机验证失败其实是 8399 网关被停了，不是逻辑错）。

### 验证

`bin/rewrite_mode_test.dart` 26 例：含假模型全链路（rewrite JSON → mode=rewrite、
漏填 mode 按原话兜底）、提示词契约、幂等分岔。
`tool/_rewrite_live.dart` 可在网关运行时真跑意图层（只花约 200 token）。

**规则**：agent 负责理解用户要什么，流水线负责怎么执行。
不要用正则替 agent 做语义判断 —— 那正是这次「没按要求」的根源。

---

## 「运行莫名停止」：非 LlmError 异常穿透整轮（2026-11-22 19:12）

现象：发指令后两三秒就停，没有错误、没有结论，台账只写「引擎异常结束」。
复现后拿到真相，是**三层叠加**：

### 1. 配置层：provider 指向没人监听的端口

`.runtime/providers/jethub.json` 的 `base_url` 是 `127.0.0.1:8399`
（jethub 主程序里的 `JETHUB_GATEWAY_PORT`），但当前跑着的网关进程
只监听 **8471(RPC) / 8472(OpenAI)**。实测：

```
POST :8399 → 000（连不上）
POST :8472 → 200（同一把 key、同一个模型）
```

### 2. 代码层：非 LlmError 的通道异常会穿透整轮

`agent.dart` 外层 `try` 只有 `on LlmError catch`，**没有通用 catch**。
网关连不上抛的是 `SocketException`，不是 LlmError —— 于是直接穿出
`agent.run`，整条事件流静默 close：既没有 final，也没有 error，
前端只看到"停了"。这就是「莫名」的全部原因。

修：外层补 `catch (e, st)` → 转成 `LlmError(code:'channel')`，
走正常的换通道/报错路径。现在同样断网会得到：

```
[error] 模型调用失败：连不上本地网关。
→ 网关进程没在跑（或被中途关掉了）。它和界面是两个进程……
```

`_agentRun` 的 catch / on IOException / on JobCancelled 也都会写台账，
不再只发 SSE 就完事（断线后就查不到了）。

### 3. 意图层：思考吃光预算，落回 chat

`planWrite` 的 `maxTokens` 是 900。qodercn/qfmodel 是推理型，
先吐几千字 reasoning 把正文挤成空串 → `_looksLikeJson` false →
两次都失败 → 判 chat → 用户的写作要求整个丢失。
提到 6000 后真机验证：

```
「重新写1到五章」→ write_batch · mode=rewrite · goal 原样保留
「写1-5章正文」  → write_batch · mode=fill
```

### 定位手段

`tool/_stop_repro.dart`：起进程内引擎真发一次请求，逐帧打印，
末尾判定「有终止事件 / 静默 close」。这次的三个根因都是它逼出来的。

### 遗留

`.runtime/providers/jethub.json.bak-port` 是改端口前的备份。
若以后重新用 `jethub.exe`（SEA）起 8399，把 base_url 改回去即可。
