import 'dart:async';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

import 'engine_launcher.dart';

/// 进程内引擎宿主：**不起服务、不占端口、不握手**。
///
/// 为什么能这么干：引擎（`engine_dart`）是纯 Dart 库，界面也是 Dart。
/// 之前那层 HTTP 只是为了让 Dart 能调 Python —— 现在两边同语言，
/// 那层就只剩成本（端口、token、1.3s 首连、孤儿进程）。
///
/// 实现上仍然走同一套路由（[LocalEngine] 用内存里的假请求调 `_route`），
/// 所以本地调用与 HTTP 调用的校验、错误码、SSE 帧完全一致 —— 不是两套逻辑。
class LocalEngineHost {
  LocalEngineHost._();

  /// 给 EngineClient 用的假基址。**不能填书库路径** —— 客户端会用
  /// `Uri.parse('$baseUrl$path')` 拼地址，路径当 host 会解析成别的东西，
  /// 结果就是每个请求都 404。这里只要保证 path 部分是 `/v1/...`。
  static const String baseUrl = 'http://local';

  static LocalEngine? _engine;
  static String? _root;

  /// 手机上的 JetHub 网关（纯 Dart）。桌面端仍然用 node 宿主，
  /// 因为那边的签到/积分/13 个渠道登录都还没搬到 Dart。
  static JethubDart? _jethub;

  /// 已经在跑的本地引擎（可能为 null）。
  static LocalEngine? get current => _engine;

  static String get projectsRoot => _root ?? '';

  /// 启动（幂等）。只建对象，不监听端口。
  static LocalEngine ensure() {
    final existing = _engine;
    if (existing != null) return existing;

    // 外部（移动端 MobileBoot、测试）可能已经指好书库根；
    // 桌面端没指过，才去问启动器要。
    final root = Paths.projectsOverride ?? EngineLauncher.projectsDir();
    // 运行态必须和启动器/Linux 侧一致：密钥、厂商覆盖、prefs、用量都在
    // `<repo>/.runtime` 下。不设这两个 override 的话，Paths.home 会退回
    // `%LOCALAPPDATA%/Snevol` —— 书能看见（书库是显式传的），
    // 但一把钥匙都读不到，界面显示"还没有配置模型"（真踩过）。
    Paths.homeOverride ??= EngineLauncher.stateDir();
    Paths.projectsOverride ??= root;
    // 内置厂商 / 提示词在仓库的 engine/ 下。不指这一下，进程内引擎的
    // engineRoot 会算到 `<exe>/../engine`（不存在），于是 siliconflow / mimo
    // 这些内置声明全都读不到 —— 界面上只看得到用户自己写进 .runtime 的那几家。
    Paths.assetsRoot ??= EngineLauncher.findEngineDir();
    Paths.ensureDirs();

    final store = ProjectStoreV2(root);
    // token 留空：本地调用没有"外部程序也能连"的问题，鉴权没必要开。
    // （HTTP 适配器仍保留 token 校验，跑测试时照旧。）
    // 安卓没有 node：起一个 Dart 版 JetHub 网关（8472），
    // 让 providers/jethub.json 那 138 个模型在手机上也能用。
    if (Platform.isAndroid || Platform.isIOS) {
      _startJethubGateway();
    }

    final server = EngineServer(
      token: '',
      store: store,
      // 手机上没有 node，也就没有 JetHub 宿主可拉；自动启动只会在后台抛错。
      // 桌面仍保持默认（true），因为设置页的面板依赖它。
      autoStartJethub: !(Platform.isAndroid || Platform.isIOS),
    );
    final engine = LocalEngine(server);
    _root = root;
    _engine = engine;
    return engine;
  }

  /// 起 Dart 版 JetHub 网关。绑定失败（端口被占）不该挡住 App 启动。
  static void _startJethubGateway() {
    if (_jethub != null) return;
    final gw = JethubDart(port: 8472);
    _jethub = gw;
    gw.start().then((_) {
      // ignore: avoid_print
      print('[jethub] dart gateway on :8472');
    }).catchError((Object e) {
      // ignore: avoid_print
      print('[jethub] dart gateway failed: $e');
    });
  }

  /// 凭据改了以后让网关重新读盘。
  static void reloadJethub() => _jethub?.invalidate();

  static bool get jethubRunning => _jethub != null;

  /// 关掉（切回外部引擎 / 退出时调用）。
  ///
  /// 顺手收掉 JetHub 宿主：它是我们拉起的 node 子进程，应用关掉它还占着 8471/8472，
  /// 下次启动会"复用"一个已经不归任何窗口管的宿主。
  static Future<void> dispose() async {
    await _jethub?.stop();
    _jethub = null;
    JetHubHost.stop();
    _engine = null;
  }
}
