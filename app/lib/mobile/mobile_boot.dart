import '../core/agent_debug.dart';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:snevol_engine/snevol_engine.dart';

/// 移动端启动时的路径与系统栏设置。
///
/// 桌面端由 `EngineLauncher` 从 exe 往上找 `.runtime` 与 `project/`；
/// Android 上没有这棵目录树，也没有用户可以看见的"exe 同级"，
/// 所以这里把引擎的运行态根钉在应用私有目录里：
///
///   `<app data>/snevol/`
///     ├─ projects/        书库（一本书一个目录）
///     └─ data/config/key/ 厂商密钥
///
/// 为什么不用 path_provider：它要多一个原生插件，而这个路径
/// （`Directory.systemTemp` 的上一级 = 应用私有目录）在不引插件的情况下
/// 就够稳定 —— cache 会被系统清理，它的父目录不会。
class MobileBoot {
  MobileBoot._();

  static String? _home;

  static String get home {
    final forced = Paths.homeOverride;
    if (forced != null && forced.isNotEmpty) return forced;
    return _home ??= _init();
  }

  static String _init() {
    final dir = _resolveRoot();
    final projects = joinPath([dir, 'projects']);
    Paths.homeOverride = dir;
    Paths.projectsOverride = projects;
    Paths.ensureDirs();
    Directory(projects).createSync(recursive: true);
    return dir;
  }

  static Future<void> prepare() async {
    final dir = home;
    await _installProviders(dir);
    await _installPrompts(dir);
  }

  /// 提示词：从安装包释放到**应用私有目录**（`<home>/prompts/zh`）。
  ///
  /// 引擎的 `Paths.dartPromptsDir` 现在优先读这里 —— 也就是说：
  /// 安装包里那份只用来做一次"出厂铺设"，之后以私有目录为准，
  /// 用户改完立刻生效（PromptStore 按 mtime 热重载），不用重新打包。
  ///
  /// 已有的文件**绝不覆盖**：那份可能已经被改过，升级时把它冲掉是灾难。
  static Future<void> _installPrompts(String home) async {
    const files = ['agent', 'tasks', 'autowrite', 'absorb', 'check', 'style'];
    final target = Directory(joinPath([home, 'prompts', 'zh']))
      ..createSync(recursive: true);
    for (final f in files) {
      final out = File(joinPath([target.path, '$f.json']));
      if (out.existsSync()) continue;
      try {
        final data = await rootBundle.loadString('assets/prompts/zh/$f.json');
        out.writeAsStringSync(data, flush: true);
      } catch (e) {
        agentTrace('warn', 'mobile_boot 失败：$e');
        // 单个文件缺失不挡启动；真缺了 PromptStore 会报出是哪一个
      }
    }
  }

  static Future<void> _installProviders(String home) async {
    // 随包的是"出厂那一套"：9 家直连 + opencode zen/go、trae、codebuddy 三条通路，
    // 一共 12 份声明。手机首次启动铺一次，之后用户改过的不会被覆盖。
    const files = [
      'anthropic', 'deepseek', 'google', 'moonshot', 'openai',
      'openrouter', 'siliconflow', 'zhipu',
      'opencode', 'trae', 'codebuddy', 'jethub', 'volcengine', 'volcengine_pay',
    ];
    final target = Directory(joinPath([home, 'providers']))
      ..createSync(recursive: true);
    for (final f in files) {
      final out = File(joinPath([target.path, '$f.json']));
      if (out.existsSync()) continue; // 用户改过的不覆盖
      try {
        final data = await rootBundle.load('assets/providers/$f.json');
        out.writeAsBytesSync(data.buffer.asUint8List());
      } catch (e) {
        agentTrace('warn', 'mobile_boot 失败：$e');
        // 单个声明缺失不该挡住启动
      }
    }
  }

  static String _resolveRoot() {
    final env = Platform.environment['SNEVOL_HOME'];
    if (env != null && env.isNotEmpty) return env;
    try {
      // Android/iOS：systemTemp 在应用沙盒内（Android 是 .../<pkg>/cache）
      final cache = Directory.systemTemp;
      return joinPath([cache.parent.path, 'snevol']);
    } catch (e) {
      agentTrace('warn', 'mobile_boot 失败：$e');
      return joinPath([Directory.current.path, 'snevol']);
    }
  }

  /// 系统栏。
  ///
  /// 要求里最硬的一条：**不要侵占通知栏**。做法是两条一起上：
  ///   1. 不进入全屏/沉浸模式，状态栏始终存在；
  ///   2. 页面内容一律包在 SafeArea 里，按 `MediaQuery.padding.top` 让位。
  /// 只做第 1 条不够 —— Android 15（targetSdk 35）默认 edge-to-edge，
  /// 内容会画到状态栏底下；只做第 2 条也不够 —— 状态栏图标会压在白底上。
  static void applySystemChrome() {
    SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Color(0x00000000),
      statusBarIconBrightness: Brightness.dark, // Android：深色图标配浅色纸面
      statusBarBrightness: Brightness.light, // iOS
      systemNavigationBarColor: Color(0xFFF2EEE6),
      systemNavigationBarIconBrightness: Brightness.dark,
    ));
    // 方向交给 MobileShell 按屏宽决定（手机锁竖屏、平板可旋转）：
    // 在这里一次性放行全部方向的话，手机横过来会得到 640×360dp 的窄条，
    // 书架只剩一排卡片、正文一行放不下几个字。
  }
}
