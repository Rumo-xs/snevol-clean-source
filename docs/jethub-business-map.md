# jethub 业务全量清单（Dart 转写基线）

> 源：`<APP_ROOT>\jethub`（宿主壳）+ `E:\harness\1\src`（插件本体，164 个 `.ts`，96,281 行）
> 口径：以盘上源码为准逐模块清点，附录是 164 个模块的完整索引 —— 用来验收「有没有漏」。

## 0. 先纠正一个量级

不是「几大类厂商」，是 **14 个渠道 + 1 个聚合网关**，其中 `buddy` 与 `workbuddy`
**共用同一套代码**（`product.ts` 里是 `'buddy' | 'workbuddy'` 联合类型，只换 base_url 与客户端版本），
所以是 **13 套独立实现 + 1 个变体**。

---

## 1. 渠道矩阵

| # | id | 名称 | 登录方式 | 余额 | 签到 | 新手任务 | 订阅额度 | 客户端身份依赖 | 模块/行数 |
|---|---|---|---|---|---|---|---|---|---|
| 1 | `codearts` | CodeArts (华为云) | OAuth2 **PKCE + DPoP**，ticket 换 STS 临时凭据 | ✅ | ✅ | — | — | 否（标准 OAuth） | 2 / 723 |
| 2 | `buddy` | CodeBuddy (腾讯) | OAuth 浏览器回调 | ✅ | ✅ | — | — | **是** | 7 / 8,397 |
| 3 | `workbuddy` | WorkBuddy (国际版) | 同 buddy（换 `www.workbuddy.ai`） | ✅ | ✖ | — | — | **是** | 复用 buddy |
| 4 | `lobsterai` | LobsterAI (有道) | OAuth 浏览器回调 | ✅ | ✅ | — | — | 部分 | 7 / 4,535 |
| 5 | `qoder` | Qoder | OAuth + **设备身份头** + wasm 签名 | ✅ | ✅ | — | — | **是** | 9 / 5,517 |
| 6 | `qodercn` | Qoder (中国版) | 同 qoder（换域） | ✅ | ✅ | — | — | **是** | 复用 qoder |
| 7 | `trae` | TRAE (字节) | OAuth 浏览器回调 | ✅ | ✅ | — | — | 部分 | 8 / 6,404 |
| 8 | `cline` | Cline | OAuth + models.dev 能力表 | ✅ | ✖ | — | ✅ 5h/周/月 | 否 | 12 / 4,434 |
| 9 | `loomy` | Loomy (讯飞) | OAuth + **微信扫码/手机号** | ✅ | ✅ | ✅ | — | 部分（`loomy-sign`） | 12 / 3,946 |
| 10 | `raccoon` | Raccoon (商汤) | OAuth + **二维码登录页** | ✅ | ✖（服务端按日发放） | ✅ | — | 部分 | 8 / 3,912 |
| 11 | `minimax` | MiniMax Code | OAuth 浏览器回调 | ✅ | ✅ | — | — | 否 | 7 / 3,452 |
| 12 | `zcode` | ZCode (智谱) | 登录页 + **阿里云验证码** | ✅ | ✅ | — | — | **是**（`zcode-identity`） | 12 / 9,416 |
| 13 | `opencode` | OpenCode | 匿名 `public` key（无 OAuth） | ✅=可用性 | ✖ | — | — | 否 | 8 / 2,649 |
| 14 | `gemini` | Gemini Code Assist | Google OAuth2 + sigstore + project 选择 | ✅ | ✖（纯配额） | — | — | 否 | 8 / 4,288 |
| — | `aggregate` | 聚合（跨渠道） | 不登录，是路由层 | ✖ | ✖ | — | — | — | 4 / 3,207 |

**「客户端身份依赖」这一列是照实标的**，不是评价。它直接影响转写分档，见 §8。

---

## 2. 业务域 A：凭据与账号生命周期

| 业务 | 实现要点 | 模块 |
|---|---|---|
| 登录编排 | 两步式：先返回 `loginUrl` 给前端开窗，本地 `127.0.0.1:<随机端口>` 收回调 | `login`（457） |
| OAuth 基元 | PKCE 对、DPoP 密钥对、code→token 交换、凭据归一化 | `oauth`（202） |
| 华为云签名 | SDK-HMAC-SHA256 canonical request | `sign`（68） |
| 凭据解析 | 从各类凭据结构里取出可用的 access/refresh/STS | `credential-resolver`（476） |
| 账号池 | 多账号登记、启用/禁用、选号策略、轮询、失效剔除 | `account-pool`（2,009） |
| 账号探测 | 主动打一次真实请求判定「活着/限流/被封/过期」 | `account-probe`（509） |
| Token 记账 | 每次调用记 prompt/completion/cached/reasoning，按项目归属 | `token-ledger`（1,105）+ `token-ledger-store`（762） |
| 永久锁定 | 账号被判定永久失效后不再重试（防反复撞墙） | `permanent-lock-store`（141） |
| 续期调度 | 到期前主动刷新，避免热路径 401 | `refresh`（114）+ `refresh-scheduler`（197） |
| 过期同步 | 把 expiry 回写到账号与模型目录 | `expiry-sync`（220）+ `provider-expiry`（106） |
| 新账号引导 | 首次登录后的能力探测与默认模型选择 | `provider-onboarding`（221） |
| 设置兼容层 | 老 settings 结构的读迁移 | `settings-compat`（113） |

**转写约束（你这次明确要求的）**：凭据一律由登录流程**现取**，不读
`jethub/data/.credentials.yaml`；落盘只用 Snevol 自己的私有目录 + 平台安全存储。

---

## 3. 业务域 B：积分 / 签到 / 用量

| 业务 | 实现 | 模块 |
|---|---|---|
| 积分总控 | 统一 `balance / dailyCheckin / onboardingTasks / subscriptionQuota` 四类能力分派 | `credits`（725） |
| 分渠道积分 | 各渠道自己的余额端点与解析 | `provider-credits`（518）+ `codearts-credits`(655) `buddy-balance-*`(721) `cline-credits`(218) `gemini-credits`(469) `lobsterai-credits`(480) `loomy-credits`(244) `minimax-credits`(461) `qoder-credits`(729) `raccoon-credits`(268) `trae-credits`(406) |
| 一键签到 | 全部账号串行签，带渠道级排除与结果汇总 | `auto-checkin`（676） |
| 用量徽章 | 状态栏读数：今日消耗、余额、到期 | `usage-badge`（309） |
| 徽章偏好 | 显示哪些指标、顺序 | `badge-preferences`（151） |
| 订阅额度窗口 | Cline 的 5 小时 / 周 / 月三档 | `badge-subscription`（171）+ `cline-quota`（227） |
| 自动徽章 | 定时刷新读数 | `auto-badge`（172） |
| 新手任务 | Loomy / Raccoon 的一次性奖励领取 | `loomy-onboarding`（237） |

---

## 4. 业务域 C：登录载体与反风控

这一域是转写里最难、也最容易被低估的部分 —— 它养着 5,000+ 行。

| 业务 | 实现 | 模块 |
|---|---|---|
| 本地登录页服务 | 宿主内起 HTTP 服务渲染登录页、收回调 | `captcha-carrier-server`(236) `zcode-carrier-page`(93) `raccoon-login-page`(562) |
| 二维码生成 | 零依赖 QR（byte 模式 / 纠错 M / 版本 1–10），宿主侧出 SVG | `raccoon-qr`（562） |
| 微信扫码登录 | 长轮询拿 code，绕开 404 回调页；含绑定手机号表单 | `loomy-wechat`(301) + `loomy-wechat-login`(512) |
| 验证码供给 | 三通道：内部载体页产 → 预取池 → 外挂 chromium 兜底 | `captcha-carrier`(206) `captcha-pool`(280) `captcha-supply`(223) `captcha-requirement`(106) `captcha-backoff`(172) `zcode-captcha`(1,138) |
| 共享 Chromium 会话 | 起 chromium + CDP：收 HttpOnly cookie、进程树清理、工具窗口、退避删 profile | `chromium-session`（1,261） |
| 设备身份 | `Cosy-MachineToken/Type/Id/Hostname/OS` 头族 | `qoder-machine`(510) `zcode-identity`(282) |
| 请求签名 | wasm 签名（qoder）、loomy 签名 | `qoder-wasm`(944) `loomy-sign`(148) `qoder-envelope`(226) |
| 窗口标题 | 会话标题同步（不影响功能） | `session-title`（206） |

---

## 5. 业务域 D：模型目录与路由

| 业务 | 实现 | 模块 |
|---|---|---|
| 模型目录 | 各渠道模型清单、能力标签、上下文窗口 | `models`(413) `model-catalog`(343) `canonical-models`(303) `aggregate-catalog`(112) |
| 目录预热/广播 | 启动期预拉、变更广播给前端 | `catalog-prewarm`(184) `catalog-broadcast`(66) `remote-catalog-gate`(223) |
| 路由闸门 | 按能力/余量/健康度决定选谁 | `model-gate`(218) |
| 串行队列 | 同账号并发收敛，避免雪崩 | `model-queue`(320) `serial-queue`(140) |
| 死模型库 | 记录 4xx/空输出，短期剔除 | `dead-model-store`（752） |
| 思考档位 | reasoning effort 的模型间翻译 | `reasoning-ladder`（182） |
| 零输出守卫 | 收下请求却零输出（声明窗口虚高）的识别与改道 | `zero-output-guard`（190） |
| 循环恢复 | 工具调用死循环的打断 | `loop-recovery`（346） |
| 重试间隔 | `Retry-After` 解析 | `retry-after`（74） |
| 缓存 | 短 TTL 结果缓存 | `ttl-cache`（151） |

---

## 6. 业务域 E：协议适配与网关

| 业务 | 实现 | 模块 |
|---|---|---|
| 适配器基类 | 适配器注册、能力查询、`prepareCall/stream` 契约 | `llm-adapter`(2,574) `llm-register-compat`(442) |
| OpenAI 兼容 | `/v1/models`、`/v1/chat/completions`、`/v1/responses` | `openai-compat`（1,196） |
| SSE 组帧 | 上游 chunk → OpenAI SSE 事件 | `sse`（1,181） |
| 消息整形 | harness 消息 ↔ 各家 wire 格式 | `message-shape`(146) `gemini-messages`(778) `minimax-messages`(693) `opencode-messages`(138) `zcode-anthropic`(843) |
| 聚合路由 | 跨渠道挑人、临期优先、失败改道 | `aggregate-adapter`(2,118) `aggregate-core`(148) `aggregate-expiry`(829) |
| auto 档 | `jet-hub-auto` 单模型入口 | `auto-adapter`（1,135） |
| 图片预算 | 图片请求的计费与限额 | `image-budget`（190） |

---

## 7. 业务域 F：服务与存储

| 业务 | 实现 | 模块 |
|---|---|---|
| 插件装配 | cordis 容器、服务 provide、apply | `index`（2,787） |
| 运行时 | provider 运行时与生命周期 | `provider-runtime`(706) `service`(578) |
| 产品定义 | 每家的 base_url / 客户端版本 / realm | `product`（576） |
| 元数据 | 厂商能力声明的唯一真相源 | `provider-registry`（384） |
| RPC | 网页/GUI 的全部接口（方法表极长） | `jet-hub-rpc`（4,294） |
| 存储 | settings / 账号 / 锁 / 记账的落盘 | `jet-hub-store`（817） |
| 备份 | 账号与配置导出导入 | `backup`（641） |
| 类型 | 全量类型定义 | `types`（1,805） |

---

## 8. Dart 转写分档

| 档 | 内容 | 判定 |
|---|---|---|
| **一档：可直接写** | OAuth2 PKCE / DPoP / 浏览器回调、本地回调服务、凭据加密存储、账号池、续期、记账、余额查询、签到、模型目录、OpenAI 兼容网关、SSE | 有标准协议依据，写出来是稳的 |
| **二档：要你配合** | 微信扫码、二维码登录页、验证码（阿里云）、cookie 登录 | 需要真机走一遍或你手动过一次码；我可以写载体页与轮询，但没法替你过码 |
| **三档：我不做** | 伪造设备指纹族（`qoder-machine`）、伪造客户端签名 / 版本（`qoder-wasm`、`loomy-sign`、`product` 里的客户端身份） | 唯一的用途是让厂商风控认不出来。这条我前面说过，现在不变 |

一档覆盖了 14 个渠道里 **codearts / cline / minimax / gemini / opencode** 的全部，
以及 buddy / trae / lobsterai / loomy / raccoon / qoder / zcode 的**登录主干**。
二档与三档只影响这些渠道的「过验证」那一步。

---

## 附录：逐模块索引（164 / 164）

### A. 渠道接入（100 个模块 / 57,673 行）

| 模块 | 行数 |
|---|---|
| `buddy-growth` | 2819 |
| `buddy-adapter` | 2738 |
| `zcode-auth` | 2188 |
| `zcode-adapter` | 2133 |
| `trae-adapter` | 2053 |
| `trae` | 1917 |
| `lobsterai-adapter` | 1818 |
| `qoder-adapter` | 1236 |
| `zcode-captcha` | 1138 |
| `cline-adapter` | 1108 |
| `qoder-wasm` | 944 |
| `buddy` | 931 |
| `minimax-adapter` | 928 |
| `loomy-adapter` | 857 |
| `zcode-anthropic` | 843 |
| `gemini-adapter` | 839 |
| `raccoon-adapter` | 830 |
| `trae-oauth` | 781 |
| `gemini-messages` | 778 |
| `zcode-upstream` | 766 |
| `qoder-credits` | 729 |
| `gemini` | 719 |
| `trae-auth` | 717 |
| `lobsterai` | 715 |
| `lobsterai-auth` | 714 |
| `minimax-messages` | 693 |
| `zcode-diagnostics` | 662 |
| `raccoon-auth` | 657 |
| `buddy-oauth` | 656 |
| `codearts-credits` | 655 |
| `qoder-product` | 650 |
| `opencode-adapter` | 646 |
| `raccoon-login-page` | 562 |
| `raccoon-qr` | 562 |
| `gemini-oauth` | 557 |
| `qoder-auth` | 556 |
| `cline-auth` | 546 |
| `buddy-auth` | 532 |
| `loomy-auth` | 524 |
| `loomy-wechat-login` | 512 |
| `qoder-machine` | 510 |
| `minimax-auth` | 488 |
| `lobsterai-credits` | 480 |
| `gemini-credits` | 469 |
| `zcode-login` | 468 |
| `buddy-balance-selector` | 461 |
| `minimax-credits` | 461 |
| `gemini-auth` | 459 |
| `cline-models` | 452 |
| `cline-oauth` | 452 |
| `opencode-capability` | 423 |
| `qoder` | 411 |
| `trae-credits` | 406 |
| `opencode-proxy` | 392 |
| `raccoon-product` | 381 |
| `raccoon-oauth` | 359 |
| `lobsterai-oauth` | 358 |
| `minimax` | 344 |
| `zcode-product` | 343 |
| `trae-product` | 337 |
| `opencode-rpc` | 335 |
| `minimax-oauth` | 327 |
| `zcode-transport` | 321 |
| `loomy-oauth` | 319 |
| `cline` | 307 |
| `loomy-wechat` | 301 |
| `cline-product` | 298 |
| `raccoon` | 293 |
| `cline-rate-limit` | 291 |
| `zcode-identity` | 282 |
| `gemini-sigstore` | 268 |
| `raccoon-credits` | 268 |
| `buddy-balance-rank` | 260 |
| `qoder-oauth` | 255 |
| `cline-models-dev` | 247 |
| `opencode-product` | 245 |
| `loomy-credits` | 244 |
| `opencode-auth` | 243 |
| `loomy-onboarding` | 237 |
| `lobsterai-product` | 235 |
| `loomy-balance-selector` | 233 |
| `loomy` | 232 |
| `cline-quota` | 227 |
| `opencode` | 227 |
| `qoder-envelope` | 226 |
| `cline-credits` | 218 |
| `lobsterai-errors` | 215 |
| `minimax-product` | 211 |
| `loomy-product` | 204 |
| `gemini-project` | 199 |
| `cline-request-log` | 190 |
| `zcode` | 179 |
| `trae-errors` | 157 |
| `loomy-sign` | 148 |
| `opencode-messages` | 138 |
| `loomy-balance-rank` | 135 |
| `cline-routing` | 98 |
| `zcode-carrier-page` | 93 |
| `sign` | 68 |
| `trae-cooldown-table` | 36 |

### B. 凭据与账号（14 个模块 / 6,632 行）

| 模块 | 行数 |
|---|---|
| `account-pool` | 2009 |
| `token-ledger` | 1105 |
| `token-ledger-store` | 762 |
| `account-probe` | 509 |
| `credential-resolver` | 476 |
| `login` | 457 |
| `provider-onboarding` | 221 |
| `expiry-sync` | 220 |
| `oauth` | 202 |
| `refresh-scheduler` | 197 |
| `permanent-lock-store` | 141 |
| `refresh` | 114 |
| `settings-compat` | 113 |
| `provider-expiry` | 106 |

### C. 积分·签到·用量（7 个模块 / 2,722 行）

| 模块 | 行数 |
|---|---|
| `credits` | 725 |
| `auto-checkin` | 676 |
| `provider-credits` | 518 |
| `usage-badge` | 309 |
| `auto-badge` | 172 |
| `badge-subscription` | 171 |
| `badge-preferences` | 151 |

### D. 登录载体与反风控（8 个模块 / 2,690 行）

| 模块 | 行数 |
|---|---|
| `chromium-session` | 1261 |
| `captcha-pool` | 280 |
| `captcha-carrier-server` | 236 |
| `captcha-supply` | 223 |
| `captcha-carrier` | 206 |
| `session-title` | 206 |
| `captcha-backoff` | 172 |
| `captcha-requirement` | 106 |

### E. 模型目录与路由（16 个模块 / 4,017 行）

| 模块 | 行数 |
|---|---|
| `dead-model-store` | 752 |
| `models` | 413 |
| `loop-recovery` | 346 |
| `model-catalog` | 343 |
| `model-queue` | 320 |
| `canonical-models` | 303 |
| `remote-catalog-gate` | 223 |
| `model-gate` | 218 |
| `zero-output-guard` | 190 |
| `catalog-prewarm` | 184 |
| `reasoning-ladder` | 182 |
| `ttl-cache` | 151 |
| `serial-queue` | 140 |
| `aggregate-catalog` | 112 |
| `retry-after` | 74 |
| `catalog-broadcast` | 66 |

### F. 协议与网关（10 个模块 / 9,959 行）

| 模块 | 行数 |
|---|---|
| `llm-adapter` | 2574 |
| `aggregate-adapter` | 2118 |
| `openai-compat` | 1196 |
| `sse` | 1181 |
| `auto-adapter` | 1135 |
| `aggregate-expiry` | 829 |
| `llm-register-compat` | 442 |
| `image-budget` | 190 |
| `aggregate-core` | 148 |
| `message-shape` | 146 |

### G. 服务与存储（9 个模块 / 12,588 行）

| 模块 | 行数 |
|---|---|
| `jet-hub-rpc` | 4294 |
| `index` | 2787 |
| `types` | 1805 |
| `jet-hub-store` | 817 |
| `provider-runtime` | 706 |
| `backup` | 641 |
| `service` | 578 |
| `product` | 576 |
| `provider-registry` | 384 |

**合计：164 个已归类模块 / 96,281 行**
；源目录实测 164 个文件 / 96,281 行。
