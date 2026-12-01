/// 路径的唯一来源 —— 对应 Python 的 `engine/snevol/paths.py`。
///
/// 与 Python 版的差别：Dart 这里全部是 **getter**，环境变量在调用时读。
/// 好处是测试可以在同一个进程里改 `SNEVOL_HOME` 再跑，不用像 Python 那样
/// 靠「在 import 之前设环境变量」这种脆弱顺序。
///
/// 跨端注意：Android 上没有 `LOCALAPPDATA`，也没有可写的 exe 同级目录，
/// 到移植那一步由外层（Kotlin / Flutter）把 `SNEVOL_HOME` 与
/// `SNEVOL_PROJECTS_DIR` 指到 app 私有目录，这里的逻辑不用改。
library;

import 'dart:io';


String joinPath(List<String> parts) {
  final cleaned = <String>[];
  for (var i = 0; i < parts.length; i++) {
    var p = parts[i];
    if (p.isEmpty) continue;
    if (i > 0) p = p.replaceFirst(RegExp(r'^[\\/]+'), '');
    if (i < parts.length - 1) p = p.replaceFirst(RegExp(r'[\\/]+$'), '');
    if (p.isNotEmpty) cleaned.add(p);
  }
  return cleaned.join('/');
}

class Paths {
  /// 测试/多实例用：直接改这两个就能把整个引擎指向别处。
  static String? homeOverride;
  static String? projectsOverride;

  /// 引擎源码根（本包所在目录的上一级），对应 Python 的 `ENGINE_ROOT`。
  /// 运行时可执行文件旁边没有源码时，用 [assetsRoot] 覆盖成资源解包目录。
  static String? assetsRoot;

  static Map<String, String> get _env => Platform.environment;

  static String get home {
    final forced = homeOverride ?? _env['SNEVOL_HOME'];
    if (forced != null && forced.isNotEmpty) return _normalize(forced);
    final base = _env['LOCALAPPDATA'];
    if (base != null && base.isNotEmpty) return joinPath([base, 'Snevol']);
    final userHome = _env['HOME'] ?? _env['USERPROFILE'] ?? '.';
    return joinPath([userHome, '.local', 'share', 'Snevol']);
  }

  static String get data => joinPath([home, 'data']);
  static String get config => joinPath([data, 'config']);
  static String get keyDir => joinPath([config, 'key']);
  static String get dbPath => joinPath([data, 'snevol.db']);
  static String get secretsPath => joinPath([home, 'secrets.json']);
  static String get logDir => joinPath([home, 'logs']);
  static String get cacheDir => joinPath([home, 'cache']);

  /// 小说库根目录。界面启动引擎时会把它指向 exe 同级的 `project/`，
  /// 于是每本书就是一个肉眼可读的目录，拷走就能带走整本书。
  static String get projects {
    final forced = projectsOverride ?? _env['SNEVOL_PROJECTS_DIR'];
    if (forced != null && forced.isNotEmpty) return _normalize(forced);
    return joinPath([home, 'projects']);
  }

  /// 内置资源（prompts / providers / contracts）的根。
  ///
  /// 重构期刻意**共用 Python 引擎那份资源**（`engine/prompts`、`engine/providers`），
  /// 两个实现读同一批文件，才不会出现「提示词改了一份、另一份没改」的漂移。
  /// 打包到没有源码的机器上时，用 `SNEVOL_ASSETS_DIR` 指到解包目录。
  static String get engineRoot {
    final forced = assetsRoot ?? _env['SNEVOL_ASSETS_DIR'];
    if (forced != null && forced.isNotEmpty) return _normalize(forced);
    return joinPath([_packageRoot, '..', 'engine']);
  }

  /// 包根目录。`dart run` 时脚本在 `<pkg>/bin/` 下；AOT 编译后是任意 exe，
  /// 那种情况必须靠 `SNEVOL_ASSETS_DIR` 显式指定。
  static String get _packageRoot {
    final here = File(Platform.script.toFilePath()).parent.path
        .replaceAll('\\', '/');
    if (here.endsWith('/bin')) {
      return here.substring(0, here.length - 4);
    }
    // 脚本在 `tool/` 这类子目录时，包根不是脚本所在目录 ——
    // 以前这里直接返回 `.../engine_dart/tool`，于是 `engineRoot` 算成
    // `tool/../engine`（不存在），厂商声明一个都读不到，报出来的却是
    // 「一个密钥都没有」。探针脚本全踩过这个坑。
    // 向上找带 `pubspec.yaml` 的那一级，那才是包根。
    var dir = Directory(here);
    for (var i = 0; i < 4; i++) {
      if (File(joinPath([dir.path, 'pubspec.yaml'])).existsSync()) {
        return dir.path.replaceAll('\\', '/');
      }
      final up = dir.parent;
      if (up.path == dir.path) break;
      dir = up;
    }
    return here;
  }

  static String get providersDir => joinPath([engineRoot, 'providers']);
  static String get promptsDir => joinPath([engineRoot, 'prompts']);
  static String get contractsDir => joinPath([engineRoot, 'contracts']);

  /// **Dart 引擎自己的提示词目录**（`engine_dart/prompts/zh`）。
  ///
  /// 别和上面的 [promptsDir] 混：那个是 Python 引擎的（`engine/prompts`）。
  /// 两个实现在过渡期共存，但提示词各管各的，否则改一份会误伤另一边。
  ///
  /// 查找顺序：`SNEVOL_PROMPTS_DIR` → exe 同级 `prompts/zh`（发布形态）→ 包根。
  ///
  /// ⚠️ 三处都找不到**不是**"不致命"：`PromptStore` 没有内置兜底，缺文件会在
  /// 第一次调用时抛 `PromptMissing`（见 prompt_store.dart 的说明）。
  /// 所以 `engine_dart/prompts/` 必须跟着代码一起入库、跟着 exe 一起发布。
  static String get dartPromptsDir {
    final forced = _env['SNEVOL_PROMPTS_DIR'];
    if (forced != null && forced.isNotEmpty) return _normalize(forced);

    // **应用私有目录优先。**
    //
    // 手机上安装包里带的那份只用来做首次释放，之后以这里为准：
    // 用户改了立刻生效（PromptStore 按 mtime 热重载），不用重新打包。
    // 桌面端如果用户改了 `~/.local/share/Snevol/prompts/zh`，同样优先于 exe 同级那份。
    final userDir = joinPath([home, 'prompts', 'zh']);
    if (File(joinPath([userDir, 'agent.json'])).existsSync()) return userDir;

    // 从可执行文件所在目录**逐级往上找**。
    // AOT 之后 `_packageRoot` 就是 exe 目录，拿不到包根，开发机上的
    // `app/build/.../Debug` 离仓库根还有五级 —— 不往上找就必然读不到提示词。
    var dir = File(Platform.resolvedExecutable).parent;
    for (var i = 0; i < 8; i++) {
      for (final cand in const ['prompts/zh', 'engine_dart/prompts/zh']) {
        final p = joinPath([dir.path.replaceAll('\\', '/'), cand]);
        if (File(joinPath([p, 'agent.json'])).existsSync()) return p;
      }
      final up = dir.parent;
      if (up.path == dir.path) break;
      dir = up;
    }
    return joinPath([_packageRoot, 'prompts', 'zh']);
  }


  /// 用户自定义厂商目录（优先级高于内置）。
  static List<String> get userProviderDirs =>
      [joinPath([home, 'providers']), providersDir];

  static void ensureDirs() {
    for (final d in [data, logDir, cacheDir, projects, keyDir]) {
      Directory(d).createSync(recursive: true);
    }
  }

  static String _normalize(String p) => p.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
}
