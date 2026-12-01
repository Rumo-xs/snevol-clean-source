# 有声小说

> 把一章正文变成「旁白 + 角色各用不同音色」的音频，逐段可试听、可重配，整章/整本可导出。
> 音频跟着书走：`<书>/audio/`，拷走整本书就是完整的。

---

## 用起来是什么样

1. 打开一章 → 工具栏**左半**出现音频控制：`▶` `波形` `时间` `配音` `调`。
2. 点「配音」→ 逐段请求云 TTS，顶部显示 `37/120`，正文里按段落出现金币大小的音频胶囊。
3. 点胶囊 → 从这一段开始播（整段，不是单句）。
4. 点「调」→ 配音工作台：角色音色、切句归属、逐段试听/重试、导出、清空。

工具栏是两栏布局：左边音频、右边文字格式，中间一道竖向分隔，两栏等宽、各自向分隔线对齐。
文字格式按钮整体右移，行为不变（撤销/加粗/引用/列表/缩进/查找替换）。

---

## 配置

### 1. ffmpeg

整章拼接、时长探测、播放（ffplay）都靠它。**找不到也不致命**：逐段合成与试听照常，
只是没有整章文件。界面会明说「缺少 ffmpeg」。

探测顺序（两个引擎共用同一份配置）：

| 顺序 | 位置 |
|---|---|
| 1 | 环境变量 `SNEVOL_FFMPEG`（exe 或 bin 目录） |
| 2 | `<home>/data/config/ffmpeg.json`（两个引擎同一个文件） |
| 3 | `PATH` |
| 4 | `<home>/tools/ffmpeg/bin`、`<repo>/tool/ffmpeg/bin`、exe 同级 |

也可以直接写这个 json，或调 `POST /v1/tts/ffmpeg`：

```json
{"ffmpeg": "D:/tools/ffmpeg/bin/ffmpeg.exe",
 "ffprobe": "D:/tools/ffmpeg/bin/ffprobe.exe",
 "ffplay": "D:/tools/ffmpeg/bin/ffplay.exe"}
```

### 2. TTS 引擎（设置 → 有声 TTS）

设置里有一个**专门的「有声 TTS」标签**，和「模型厂商」分开。那里是唯一需要配的地方：
选引擎 → 选模型 → 选音色 → 试听。密钥也在那一页填（复用同一份 registry）。

目前支持两类协议：

| 协议 | 说明 | 代表 |
|---|---|---|
| `openai-speech` | `POST {base}/audio/speech`，返回二进制音频 | 硅基流动（CosyVoice）、OpenAI |
| `mimo-chat` | `POST {base}/chat/completions`，音频 base64 在 `choices[0].message.audio.data` | 小米 MiMo |

#### 小米 MiMo

- 地址 `https://api.xiaomimimo.com/v1`，认证头是 **`api-key`**（不是 `Authorization: Bearer`）。
- 三个模型：
  - `mimo-v2.5-tts` —— 9 个预置音色：`mimo_default` / 冰糖 / 茉莉 / 苏打 / 白桦 / Mia / Chloe / Milo / Dean
  - `mimo-v2.5-tts-voiceclone` —— 声音克隆，`audio.voice` 传参考音频的 **base64**（仅 mp3/wav），**并发 1**
  - `mimo-v2.5-tts-voicedesign` —— 音色设计，用一句描述生成声音（设置页的「音色描述」框）
- 合成文本放在 `messages[]` 里 `role=assistant` 的那条；音色设计额外需要一条 `role=user` 的描述。

引擎按 `engine/providers/mimo.json` 的 `tts` 段读这些声明，所以以后模型/音色变了，
改 json 就行，不用改代码。

### 3. 声音克隆

设置页「声音克隆」里上传一段 5–30 秒、干净无背景音乐的 mp3/wav：

- 文件会被**复制**进 `<home>/tts/clones/`，不是引用原路径（原文件挪走也不影响历史配音重建）。
- 命名后，它会以 `clone:<名字>` 的形式出现在音色下拉里，可以直接分配给角色。
- 合成时自动换成 `mimo-v2.5-tts-voiceclone`，并把音频读成 base64 塞进 `audio.voice`。
- **并发自动降到 1**：只要这一章里任何一个角色用了克隆音色，整章就串行合成 ——
  这是上游限制，不是我们保守。

### 4. 选哪家（默认顺序）

书里的 `cast.json` 优先；没配过就看全局设置；都没有才自动挑：
`siliconflow` → `openai` → 任何有密钥的 OpenAI 兼容厂商。

### 5. 音色

- 内置 13 个（硅基流动 8 + OpenAI 5），写在代码里只作兜底。
- 自定义：`<home>/tts/voices.json`，数组，字段
  `{provider, model, voice, label, gender, tags}`。
- 按书分配：`<书>/audio/cast.json`，跟着书走。

自动分配规则：按角色卡里的性别挑音色，**先避开旁白与「未知」已占的声音**；
同类音色不够时才允许重复（宁可撞音，也不能没声音）。

---

## 数据在哪

```
<书>/
  audio/
    cast.json                 # 旁白 / 未知 / 每个角色的音色与语速
    ch001/
      s0000.mp3 ...           # 每段一个文件，文件名 = 段序号
      manifest.json           # 段落、hash、时长、状态
      progress.json           # 合成进度（1.2s 轮询就是读它）
      chapter.mp3             # 整章（ffmpeg 拼接）
    preview/                  # 试听缓存（按 文本+音色+语速 的 hash）
    exports/                  # 整本导出
```

`manifest.json` 里的 `source_hash` 是正文指纹：正文改了，`stale=true`，
界面会提示音频过期，但**不会自动删**（用户可能还想听旧版）。

---

## 几个刻意的取舍

**逐段缓存，按文本 hash 去重。** 改一句只重合成一句。重复点「配音」不会重复花钱 ——
冒烟测试里断言了「二次合成新增请求数 = 0」。

**失败不中断整章。** 某段 429 / 超时只把那段标红，其余继续；那一段可以单独重试
（`POST .../segments/{index}/run`），重试后会自动重拼整章。

**切句不用模型。** 中文小说有稳定书面约定：引号内是对白、`名字：` 是对白、
括号里是心里话、其余是旁白。按规则切比让模型判断更稳、更便宜，而且可解释 ——
归属错了改角色名就能修。说话人在前（`林知夏说：「…」`）与在后（`「…」林知夏说`）都认。

**播放用 ffplay 而不是插件。** 项目刻意零第三方依赖（见 `app/pubspec.yaml`）。
代价：没有真「暂停」（暂停 = 记位置 + 杀进程 + 重起），整章进度是估算值。
内联试听每段几秒到几十秒，这个代价可以忽略。

**正文仍是单个 TextField。** 音频胶囊是 TextPainter 算出段落末尾位置后浮在上面的。
拆成段落控件会毁掉撤销栈、选区、输入法和滚动 —— 为一个胶囊不值得。

---

## 已知边界

| 边界 | 现状 |
|---|---|
| 移动端播放 | `ffplay` 不存在，只能看状态、不能放；合成不受影响（在引擎侧） |
| 没有 ffmpeg | 逐段可播、可导出单段，没有 `chapter.mp3`、时长显示 `--:--` |
| 极长章节 | 并发 3，一章 300 段大约 2–5 分钟（取决于上游延迟） |
| 成本 | 按字符计费，无内置估算；「全部重配」会二次确认 |
| 跨引擎 | Dart / Python 写同一份 `audio/` 与 `cast.json`，字段逐字一致；**MiMo 协议目前只在 Dart 引擎实现**（Python 侧仍是 openai-speech） |

---

## 验证

```bash
# Dart 引擎（起本地假 TTS，返回真 mp3，跑通切句→合成→缓存→单段重试→导出）
cd engine_dart && dart run tool/tts_smoke.dart

# MiMo 协议 + 声音克隆（校验 api-key 头、messages 结构、base64 样本、并发 1）
cd engine_dart && dart run tool/tts_mimo_smoke.dart

# Python 引擎（同一套断言）
python tests/tts_smoke_py.py

# 界面
cd app && flutter test test/tts_ui_test.dart
```

两边都断言了：段数一致、全部 ok、请求数 = 段数、二次合成零请求、单段重试只打一次、
整章文件生成、时长可探测、角色不与旁白撞音。

---

## Agent 能替你把哪些事做完

Agent 拿到的是**同一批工具**（`schemaList` 全量下发，只有只读子代理会被裁掉）。
所以「把这本书做成有声书」可以不打开工具栏、全程用一句话推进：

| 动作 | 工具 | 说明 |
|---|---|---|
| 看现在什么状态 | `tts_status` | 引擎是否配好、每个角色什么音色、整本合到第几章、多少章已有音频 |
| 换引擎 / 模型 / 音色 | `tts_setup action=backend` | 跨书生效；会先检查这家有没有密钥，缺了就直接说"别切" |
| 用一段音频做克隆 | `tts_setup action=clone_add` | 需要 `name` + 本地 `path`（mp3/wav/m4a） |
| 删克隆 | `tts_setup action=clone_remove` | |
| 分配角色音色 | `tts_cast auto` / `set` | 书级；`auto` 按性别错开，避开旁白 |
| 合成一章 | `tts_synthesize scope=chapter` | 后台跑，立即返回 |
| 合成整本 | `tts_synthesize scope=book` | 后台**串行**逐章跑，避免把上游打到限流；可用 `from`/`to` 限定范围 |
| 导出 | `tts_export scope=chapter\|book` | 同步等 ffmpeg 拼完，返回真实文件路径 |

一条典型指令：「把这本书做成有声书，旁白用低沉一点的，主角单独一个声音，做完导出」
→ `tts_status` → `tts_cast auto` → `tts_cast set` → `tts_synthesize scope=book` → `tts_export scope=book`。

### 做不到的四件事（是设计，不是缺口）

| 做不到 | 原因 |
|---|---|
| 替你填 API key | 密钥**不该进模型上下文**。这是唯一必须人工的一步：设置 → 有声 TTS → 填密钥 |
| 取消正在跑的合成 | 取消是界面动作（工具栏/工作台）。让模型决定"停"容易误判 |
| 重试单个失败段 | 失败的段落和它的文本强相关，工作台里点一下更准；Agent 只能整章重跑 |
| 关掉 App 后继续跑整本 | 后台任务活在引擎进程里。App 退出，任务就停 —— 重开后不会自动续跑，重新 `scope=book` 会跳过已有段（缓存） |

### 实测

`dart run tool/agent_tts_smoke.dart` 直接调 `Tools.execute`（不经过模型），
覆盖：工具在 schema 里 → 状态 → 切换引擎 → 自动分配 → 单章合成 → 整本串行合成 →
整本导出（校验文件存在）→ 克隆增删 → 复用克隆时并发降到 1。

---

## 接口

| 方法 | 路径 | 作用 |
|---|---|---|
| GET | `/v1/tts/status` | ffmpeg 是否就绪、有 key 的厂商、音色表 |
| POST | `/v1/tts/ffmpeg` | 写死 ffmpeg 路径 |
| GET/PUT | `/v1/tts/settings` | 全局：后端 / 模型 / 音色 / 音色描述 |
| POST | `/v1/tts/preview` | 无项目试听（设置页用） |
| POST | `/v1/tts/clones` | 上传克隆参考音频（复制进 home） |
| DELETE | `/v1/tts/clones/{name}` | 删除克隆音色 |
| GET/PUT | `/v1/projects/{pid}/tts/cast` | 读 / 配音色表 |
| POST | `/v1/projects/{pid}/tts/preview` | 试听一句（300 字以内） |
| GET | `/v1/projects/{pid}/tts/chapters/{cid}` | 状态：段落、进度、整章文件 |
| GET | `/v1/projects/{pid}/tts/chapters/{cid}/script` | 只切句不合成（花钱前先看） |
| POST | `/v1/projects/{pid}/tts/chapters/{cid}/run` | 开始合成（`force` 忽略缓存） |
| POST | `/v1/projects/{pid}/tts/chapters/{cid}/segments/{i}/run` | 单段重试 |
| POST | `/v1/projects/{pid}/tts/chapters/{cid}/export` | 导出本章 |
| POST | `/v1/projects/{pid}/tts/book/export` | 导出整本 |
| DELETE | `/v1/projects/{pid}/tts/chapters/{cid}` | 清空本章音频（正文不动） |

Agent 侧对应工具：`tts_status` / `tts_cast` / `tts_synthesize` / `tts_export`。
