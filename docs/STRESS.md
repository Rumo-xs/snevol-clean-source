# 压力测试与鲁棒性

> 目标不是覆盖率，而是**把已经出过事的地方钉住**，并且在新技术进来时沿用同一套判据。
> 全部可复现：一条命令，隔离运行态，不碰用户书库。

---

## 怎么跑

```bash
cd <repo>
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
  engine/.venv/Scripts/python.exe -m tests.stress.runner

# 只跑某一轮
... -m tests.stress.runner --only http
# 连跑 N 遍抓偶发（持续压测）
... -m tests.stress.runner --repeat 3
# 加真实模型驱动的 Agent 轮次（要先配好厂商）
SNEVOL_STRESS_REAL=1 ... -m tests.stress.runner --all
```

报告落盘：`.runtime/stress/<MMDD-HHMMSS>-<轮次>.json`（逐条 PASS/FAIL + 耗时 + 附注）。

**隔离**：`tests/stress/harness.py` 把 `SNEVOL_HOME` 指到 `.runtime/stress-home`，
关掉 JetHub / 厂商直连侧载。跑之前 `assert_isolated()` 会检查两件事 ——
home 不是真实运行态、隔离环境里没有真实密钥。不满足就立刻失败，不允许带着污染跑。

> 为什么要这一条：早期压测直接跑在 `.runtime`（真实运行态）上，
> 里面既有用户的用量账本，也有一个活着的 JetHub 网关 ——
> 结果记忆回落真的发起网络请求，单章卡在 600s 读超时上，
> 整轮测试看起来像「死锁」。

---

## 轮次

| 轮次 | 验什么 | 用例数 | 典型耗时 |
|---|---|---|---|
| `base` | 存储并发、边界输入、流水线续跑、长程上下文、静默降级 | 68 | ~45s |
| `http` | 真 uvicorn：鉴权、并发、8MB 上限、畸形 JSON、URL 穿越、SSE | 10 | ~30s |
| `data` | 盘上文件被写坏的 12 种情况（BOM / 截断 / GBK / 孤儿 / 坏库） | 12 | ~20s |
| `eventloop` | 重活跑着时别的请求还活着吗 | 4 | ~10s |
| `integrity` | 书库体检与修复（新功能自测） | 6 | ~12s |
| `agent` | 真实模型下的 Agent 行为（要 `SNEVOL_STRESS_REAL=1`） | 3 组 | 分钟级 |

合计 100 条不依赖模型的用例；2026-10-30 连跑两遍 **200/200 通过**。

---

## 这一轮改了什么（都有对应用例）

### 真缺陷

| # | 缺陷 | 现象 | 修法 | 用例 |
|---|---|---|---|---|
| 1 | `project.json` 带 UTF-8 BOM 读不出来 | 记事本另存一次，这本书从列表里消失 | 统一走 `textio.read_text`（UTF-8-sig → GB18030 回落） | `data.BOM 的 project.json` |
| 2 | 章节是 GBK 时整章读成 U+FFFD | 用户以为文件坏了，一保存乱码就被写回 | `read_chapter` 按字节解码并回落 GB18030 | `data.GBK 章节不乱码` |
| 3 | 会话文件写坏后静默当空 | 下一轮 append 直接覆盖，几十轮对话无声消失 | 坏文件改名 `session.json.corrupt-*` 留证，只留最近 3 份 | `data.坏会话留证` |
| 4 | `save()` 的临时文件名写死，未加锁 | 后台回落 / 用户保存 / agent 改设定并发时互相踩，可能读到半截 JSON | 临时名带 pid+线程号，整段持 RLock，replace 前 fsync | `base.读写并发无半截` |
| 5 | `_write_chapter` 先写文件后校验章节 | 章节不存在时留下孤儿 md（之后被当成真章节读） | 先校验再落盘 | `data.孤儿 md 不参与整本` |
| 6 | 删章只摘目录 | 事实 / 状态 / 快照全留着，继续喂进后续上下文 | 连带清理 facts / states / facts_tried / 快照目录 | `data.删章清记忆` |
| 7 | 后台回落裸 `create_task` | 连按保存叠出 N 路 LLM；异常无人收（只打到 stderr） | 新增 `project/jobs.py`：按 key 去重 + 并发上限 2 + 异常记账 | `http.并发保存不串` |
| 8 | 回落 / 摘要 / 审阅无超时 | 上游卡住时流水线停在 `chapter_done` 之后一动不动 | `asyncio.wait_for` 兜底（回落 180s / 记账类 180s / 工具内 180s） | `base.流水线续跑` |
| 9 | Agent 工具执行期间持全局锁跨 await | `refresh_summary` 等模型时，别处写书全部堵死 | 去掉外层 `store.locked()`，写操作统一走 `store.transaction` | `http.压完仍健康` |
| 10 | `add_debt` / `update_character` 用 `len+1` 拼 id | 删过一条就撞号，改了角色卡像没反应 | `store.next_id()` 取最小可用编号 | 工具冒烟 |
| 11 | 记账类调用没带 `project_id` | 摘要 / 事实 / 状态的消耗算不到这本书头上 | 7 处 `CompletionRequest` 补 `project_id` | — |
| 12 | 快照时间戳撞毫秒 | 同一毫秒两次写，后一份覆盖前一份 | 撞了就往后挪 1ms 找空位 | `data.快照轮转不覆盖` |

### 测试自身的失效（也会骗人，一并修了）

| 现象 | 根因 | 修法 |
|---|---|---|
| `t08` 三条流水线用例永远失败（「一章都没建」） | 假 `_call` 少一个 `project_id` 关键字，TypeError 被 pipeline 吞成 `error` 事件 | 假调用改成 `**_kw` 签名 |
| 压测把假账记进用户账本、还会真的打模型 | `SNEVOL_HOME` 指向真实 `.runtime`（里面有密钥和活着的 JetHub） | 隔离到 `.runtime/stress-home`，加 `assert_isolated()` 防线 |
| 「导航切到模型页」「从上游获取模型」两条 UI 用例失败 | 厂商页改成 master-detail 之后，厂商名/按钮文字在页面上出现两次；弹出菜单项文字变成「厂商 · 模型数」 | 断言改成 `findsWidgets`、按钮按 tooltip 定位、菜单项用 `textContaining` |

> 第二条最值得记：**一个测试如果会污染真实数据，它迟早会被关掉。** 隔离是压测能不能长期跑下去的前提。

### 结构加固（不是修 bug，是留余量）

- `find` / `transform` / `export` / `health` / `impact` / `style` / 上下文装配全部
  `asyncio.to_thread`：单进程 uvicorn 只有一条循环，同步 CPU 活会把整台引擎占住。
  **实测口径**：一本 6MB / 12 章的书，单项重活只占循环 100–300ms，
  所以在今天的体量上这条不是「修了一个现网故障」，是给百章书留的余量。
- `store.to_dict` 改用 `model_dump(mode="json")`，省掉一次整书序列化。

### 新功能

**书库体检与修复** —— `GET /v1/system/integrity` / `POST /v1/system/integrity/repair`

```json
{
  "summary": {"projects": 4, "unreadable": 1, "errors": 1, "warnings": 3,
              "chapters": 3, "words": 1500},
  "projects": [{"project_id": "...", "issues": [
      {"code": "chapter_file_missing", "level": "error", "detail": "ch002 在目录里但磁盘上没有正文"}
  ]}]
}
```

检出项：`project_unreadable` / `chapters_dir_missing` / `chapter_file_missing` /
`orphan_chapter_file` / `words_mismatch` / `content_changed_outside` /
`dangling_facts` / `dangling_states` / `order_duplicated` / `snapshot_overflow` /
`backup_available`。

修复原则：**只报告、不擅自删**。孤儿正文挪到 `chapters/_orphan/`；
缺失的正文补空文件（原内容不可恢复，但「这章是空的」必须可见）；
坏 `project.json` 先从 `project.json.bak` 恢复并把坏文件改名留证；
两者都不可用时明确回 `unrecoverable`，不假装修好了。

配套：`save()` 现在每次都维护一份 `project.json.bak`（一次 copy，薄书 ~4ms、
1MB 的厚书 ~12ms）。这是「同步盘写坏 project.json」唯一的活路。

**后台任务可观测**：`GET /v1/system/jobs` 返回在跑的后台回落任务、跑了多久、最近错在哪。

---

## 还没做的

- `agent` 轮次（t05/t10/t11）需要真实模型与密钥，本机未在隔离环境跑通；
  它验的是「模型会不会乱动文件」，属于行为回归，建议每次改系统提示词后手动跑一次。
- 双引擎同时写同一本书（界面层已用单实例锁挡住）未做进程级验证。
- 磁盘写满（`ENOSPC`）没有注入测试：`save()` 的 OSError 分支写得保守
  （不重试、清临时文件、抛出），但没有实测覆盖。
- `save()` 现在每次多一次 `.bak` copy：薄书 ~4ms、1MB 的厚书 ~12ms，
  属于「拿一次写盘换一条命」，但如果以后要压到 10ms 以内，可以改成
  「距上次备份超过 N 秒才刷新」。
