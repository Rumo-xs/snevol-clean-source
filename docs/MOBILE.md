# 移动端（Android）

手机与平板共用一套代码、两套外壳。桌面端的编辑能力基本都在，只是重新组织了导航。

## 构建

环境在本机是 `<SDK_ROOT>`（flutter / jdk）+ `%LOCALAPPDATA%\Android\Sdk`。

```bat
scripts\build-apk.bat        :: 一条命令：出 universal + split，并打印每个包的 ABI
```

手工等价：

```bash
export 海外影视A_HOME=<SDK_ROOT>/jdk
export ANDROID_HOME=<USER_HOME>/AppData/Local/Android/Sdk
cd app
flutter build apk --release                      # 通用包（三架构，约 71MB）
flutter build apk --release --split-per-abi      # 三份，arm64 约 38MB
```

**踩过的坑：`--target-platform android-x64` 会写进同一批默认路径**，
把 `app-release.apk` 覆盖成**只有 x86_64** 的包。真机装它就是
"安装包中指令集与当前设备系统的 ABI 均不匹配"（我第一次给你的就是它）。
那个参数只该在给模拟器快速迭代时用，而且用完必须重新出包。
任何时候都用这条核对：

```bat
%LOCALAPPDATA%\Android\Sdk\build-tools\34.0.0\aapt.exe dump badging 包路径 | findstr native-code
```

产物：`app/build/app/outputs/flutter-apk/app-*.apk`。
包名 `cn.snevol.snevol`，应用名「<NICKNAME>」，minSdk 24 / targetSdk 36。

## 屏幕分工

| | 手机（< 720dp） | 平板（≥ 720dp） |
|---|---|---|
| 导航 | 底部标签栏，4 个入口 | 左侧 `NavigationRail`，4 个入口 |
| 写作 | 章节列表 → 全屏编辑器（进编辑器隐藏底栏） | 章节列 + 正文双栏 |
| 书架 | 单列卡片 | 单列卡片（留白更宽） |

4 个一级入口：书架 / 写作 / 设定 / 设置。依据设计笔记第 1 条（≤5，3–4 最佳），
桌面那条侧栏在手机上放不下，所以压成底栏；平板横过来用侧轨，把宽度留给正文。

## 落地规则对照

| 规则 | 实现 |
|---|---|
| 正文 ≥17px | `M.body = 17`，正文编辑区 18 / 行高 1.85 |
| 点击区 ≥44 | `M.tap = 48`，所有列表行/按钮不小于它 |
| 一页一事 | 书架只挑书、写作只写、设定只看设定、设置只设置 |
| 保留上下文用底部弹窗 | 选模型用 `showModalBottomSheet`（`ModelMenu`） |
| 禁止卡片套卡片 | `MCard` 不提供"内嵌卡片"的口子，分组靠留白 |
| 首次空状态指向主操作 | 空书架 → 全屏「写第一本」+ 导入示例 |
| 搜索空状态 | 插图 + 说明命中了什么 + 关键词建议 + 「清除搜索」 |
| 操作随上下文显隐 | 进编辑器隐藏底栏；保存按钮在脏数据时才可点 |

## 不侵占通知栏（硬要求）

三条一起做，缺一条都会压到状态栏：

1. `SystemUiMode.manual` + `overlays: SystemUiOverlay.values`（不进沉浸模式）；
2. **所有页面经过 `MPage`**，它内部统一 `SafeArea(top: true)`；
   移动端只有一个页面壳，不会出现"某个页面忘了让位"；
3. 状态栏图标设为深色、背景透明 —— 内容让位后底下是纸色，图标要能看见。

`targetSdk = 36` 时 Android 强制 edge-to-edge，第 2 条是唯一可靠的兜底。
回归用例 `test/mobile_layout_test.dart` 用 `MediaQuery.padding.top = 28` 断言
页面第一个可交互元素的顶边不小于 28。

## 运行态与数据

手机上不存在 `engine/.venv` 或 `project/` 那棵树，所以启动时把引擎的运行态
钉在应用私有目录（`Directory.systemTemp` 的上一级，不引 path_provider）：

```
<app data>/snevol/
  ├─ projects/<书名>/        书库（book.json + chapters/ + memory/）
  ├─ providers/*.json        8 家直连厂商声明（随包铺一次）
  └─ data/config/key/*.json  厂商密钥（在「设置 → 厂商密钥」里填）
```

- **示例书**：`assets/sample/tuichao/`（《退潮》17 章 / 5.3 万字），
  空书架上一键导入，重复导入不覆盖已改正文。
- **密钥**：手机上填的密钥存本机，写完后 `POST /v1/providers/reload` 让引擎重扫。
- **JetHub 宿主**：需要 node，Android 上没有，移动端关掉自动拉起
  （`autoStartJethub: false`），避免后台抛未捕获异常。

## 自己起模拟器（推荐用脚本）

```bat
scripts\android-emulator.bat              :: 手机 hgdj30（720x1280 @320）
scripts\android-emulator.bat tablet       :: 平板 snevol_tablet（Pixel Tablet）
scripts\android-emulator.bat --fresh      :: 清数据重来（首次 / 状态乱了）
scripts\android-emulator.bat --no-install :: 只起模拟器
scripts\android-emulator.bat --headless   :: 不弹窗口（截图/录屏用）
```

脚本做的事：起 AVD → 等 `sys.boot_completed=1` → `adb install -r` 那个 x86_64 包 →
`am start` 拉起来。跑完会打印几个常用命令（看日志 / 截图 / 切平板尺寸 / 关掉）。
**跑完的 cmd 窗口别立刻关**：模拟器是这个窗口的子进程，关窗口会把它一起结束。

手动等价命令：

```bat
set SDK=%LOCALAPPDATA%\Android\Sdk
"%SDK%\emulator\emulator.exe" -avd hgdj30 -gpu auto -no-boot-anim
"%SDK%\platform-tools\adb.exe" wait-for-device
"%SDK%\platform-tools\adb.exe" install -r app\build\app\outputs\flutter-apk\app-x86_64-release.apk
"%SDK%\platform-tools\adb.exe" shell am start -n cn.snevol.snevol/.MainActivity
```

Flutter 侧也可以：`flutter emulators` 看列表、`flutter emulators --launch hgdj30`、
`flutter devices` 确认、`flutter run -d emulator-5554` 起带**热重载**的开发会话。

常见问题：
- **画面花屏/黑屏** → 把 `-gpu auto` 换成 `-gpu swiftshader_indirect`（软件渲染，慢但稳）。
- **卡在开机** → 加 `--fresh`；再不行看 `%TEMP%\AndroidEmulator\`。
- **`adb devices` 里是 offline** → 正常，等 30–60 秒；一直不行就 `adb kill-server` 后重试。
- **改了代码没变** → 装的是 release 包，得重新 `flutter build apk --release --target-platform android-x64`；
  想边改边看就用 `flutter run -d emulator-5554`。

## 真机验证（API 30 模拟器）

本机 SDK 的 `system-images/android-30/google_apis/x86_64/` 少了 `system.img`，
模拟器起不来；Google 直连不可达，但腾讯镜像可用：

```bash
# 1. 从腾讯镜像取（约 1.4GB）
curl -x http://127.0.0.1:62220 -L -o sysimg-30.zip \
  https://mirrors.cloud.tencent.com/AndroidSDK/sys-img/google_apis/x86_64-30_r16.zip
# 2. 解到镜像目录（zip 内是 x86_64/…）
unzip -o sysimg-30.zip -d $ANDROID_HOME/system-images/android-30/google_apis
# 3. 起 AVD（WHPX 可用，约 90s 起来）
emulator -avd hgdj30 -no-window -no-audio -no-boot-anim -no-snapshot -wipe-data
adb install -r app-x86_64-release.apk && adb shell am start -n cn.snevol.snevol/.MainActivity
```

验证过的路径：空书架 → 导入示例 → 写作章节列表 → 正文编辑（底栏隐藏）→
设定（前提/角色）→ 设置（厂商密钥列表）→ 平板尺寸（`wm size 1440x2560` +
`wm density 320` = 720dp）切成侧轨 + 双栏。状态栏始终完整、内容在其下方。

真机上抓到并修掉的两处：
1. 空书架同时有 FAB「新建」和主按钮「写第一本」，FAB 压住「导入示例」——
   空态不再显示 FAB（两个入口做的是同一件事）。
2. 正文输入框吃了主题的外框内边距，正文被框在一个方框里——
   改用 `InputDecoration.collapsed`。

## 数据在哪（PC 与手机是两套）

| 位置 | 内容 |
| --- | --- |
| `<APP_ROOT>//project//<书名>//` | **PC 书库正本**：`book.json` + `chapters/` + `memory/` + `knowledge/` + `skills/` |
| `<APP_ROOT>//.runtime//data//config//key//` | PC 的厂商密钥（`JETHUB_API_KEY.json` 等） |
| `<APP_ROOT>//.runtime//providers//` | 厂商声明覆盖（138 个 jethub 模型就在 `jethub.json` 里） |
| `<APP_ROOT>//.runtime//prefs.json` | 上次选的模型、档位 |
| `<APP_ROOT>//.runtime//usage.jsonl` | 每次调用的 token 账 |
| 手机 `/data/user/0/cn.snevol.snevol/snevol/` | 手机的 `projects/` `providers/` `data/config/key/` `prefs.json` |

**两边不通**：Android 是应用沙盒，手机那份是装的时候新建的；PC 的 8 本书不会自动出现在手机上。
手机首次启动会铺 8 家厂商声明（`assets/providers/`），密钥要在「设置 → 厂商密钥」里填。

## 已知未做

- **AI 生成**：手机端只做了「选模型 / 填密钥」，没有做生成面板（Agent 轨迹、
  续写按钮）。引擎与接口都在，缺的是移动端交互设计。
- **知识库 / 技能包**：接口有，UI 未接。
- **平板横屏分栏的自适应宽度**：章节列固定 320，未做可拖拽。
