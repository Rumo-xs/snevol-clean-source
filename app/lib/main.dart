import 'dart:io' show File, Platform, exit;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';

import 'core/app_state.dart';
import 'core/brand.dart';
import 'core/ink_title.dart';
import 'core/engine_client.dart';
import 'core/engine_launcher.dart';
import 'core/local_engine.dart';
import 'core/native_bridge.dart';
import 'core/single_instance.dart';
import 'core/window_chrome.dart';
import 'core/theme.dart';
import 'features/shell.dart';
import 'mobile/mobile_boot.dart';
import 'mobile/mobile_shell.dart';

/// 移动端与桌面端共用同一个 AppState / 引擎，只换外壳。
bool get _isMobile => Platform.isAndroid || Platform.isIOS;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (_isMobile) {
    // 手机上没有"第二个窗口"，也没有 user32：跳过单实例与标题栏，
    // 只做两件事 —— 把运行态钉到应用私有目录、把系统栏设成不吞通知栏。
    MobileBoot.applySystemChrome();
    // 先铺资源再起引擎：顺序反了，第一帧读到的是空厂商列表
    await MobileBoot.prepare();
    runApp(const SnevolApp());
    return;
  }
  // 只允许一个实例：第二个窗口 = 第二个引擎 = 同一本书被两个进程写。
  // 已经开着的话，把那个窗口提到前台，自己退出。
  if (!SingleInstance.acquire()) {
    await SingleInstance.raiseExistingWithRetry();
    exit(0);
  }
  initNativeBridge();
  runApp(const SnevolApp());
  // 首帧之后才有窗口句柄：把系统标题栏刷成深色，不然顶部一条亮边很廉价
  WidgetsBinding.instance.addPostFrameCallback((_) => WindowChrome.applyDarkTitleBar());
}

class SnevolApp extends StatefulWidget {
  const SnevolApp({super.key});

  @override
  State<SnevolApp> createState() => _SnevolAppState();
}

class _SnevolAppState extends State<SnevolApp> {
  AppState? _state;
  EngineLaunchError? _error;
  String _status = '正在启动引擎…';
  bool _starting = false;
  AppLifecycleListener? _life;

  @override
  void initState() {
    super.initState();
    // 退出时把自己拉起的引擎一起关掉，别留孤儿进程
    _life = AppLifecycleListener(
      onExitRequested: () async {
        EngineLauncher.stop();
        LocalEngineHost.dispose();
        return AppExitResponse.exit;
      },
    );
    _boot();
  }

  @override
  void dispose() {
    _life?.dispose();
    _state?.dispose();
    EngineLauncher.stop();
    LocalEngineHost.dispose();
    super.dispose();
  }

  /// 先找引擎：环境里指定了就用，没有就自己拉一个。
  /// 这一步以前不存在，所以双击 exe 永远停在「引擎未启动」。
  Future<void> _boot() async {
    if (_starting) return;
    setState(() {
      _starting = true;
      _error = null;
      _status = '正在查找引擎…';
    });
    AppState? created;
    try {
      // 默认**进程内**：界面与引擎同进程，没有端口、token、握手。
      // 只有显式给了外部地址/端口（dev.py、远程引擎、或者想用 Python 引擎的全功能）才走 HTTP。
      final env = Platform.environment;
      final wantExternal = (env['SNEVOL_ENGINE_URL']?.isNotEmpty ?? false) ||
          (env['SNEVOL_PORT']?.isNotEmpty ?? false) ||
          env['SNEVOL_ENGINE_IMPL'] == 'http';
      if (!wantExternal) {
        final engine = LocalEngineHost.ensure();
        if (!mounted) return;
        setState(() {
          _status = '进程内引擎 · ${LocalEngineHost.projectsRoot}';
        });
        created = AppState(
          client: EngineClient(baseUrl: LocalEngineHost.baseUrl, token: '', local: engine),
        );
        await created.boot();
        // 起不来时界面只有一个"引擎未启动"，光看窗口分不清是探活失败、
        // 目录指错还是建库抛异常 —— 这一行把三件事一次说清。
        debugPrint('[engine] local root=${LocalEngineHost.projectsRoot} '
            'status=${created.statusDetail} projects=${created.projects.length}');
        created.startHealthWatch();
        if (!mounted) {
          created.dispose();
          return;
        }
        setState(() {
          _state = created;
          _starting = false;
        });
        return;
      }

      final endpoint = await EngineLauncher.resolve();
      if (!mounted) return;
      setState(() {
        _status = endpoint.spawned
            ? '已拉起引擎 · ${endpoint.baseUrl}'
            : '已连接引擎 · ${endpoint.baseUrl}';
      });

      created = AppState(
        client: EngineClient(baseUrl: endpoint.baseUrl, token: endpoint.token),
      );
      await created.boot();
      created.startHealthWatch();
      if (!mounted) {
        created.dispose();
        return;
      }
      setState(() {
        _state = created;
        _starting = false;
      });
    } on EngineLaunchError catch (e) {
      created?.dispose();
      if (mounted) {
        setState(() {
          _error = e;
          _starting = false;
        });
      }
    } catch (e) {
      created?.dispose();
      if (mounted) {
        setState(() {
          _error = EngineLaunchError('$e');
          _starting = false;
        });
      }
    }
  }

  /// 引擎中途死掉/连接断了：重新拉起一个并换连接，不用关掉整个程序。
  Future<void> _revive() async {
    final st = _state;
    if (st == null) {
      await _boot();
      return;
    }
    if (st.client.isLocal) {
      st.markConnecting('正在重连进程内引擎…');
      await st.attach(EngineClient(
        baseUrl: LocalEngineHost.baseUrl,
        token: '',
        local: LocalEngineHost.ensure(),
      ));
      return;
    }
    st.markConnecting('正在重启引擎…');
    EngineLauncher.stop();
    try {
      final endpoint = await EngineLauncher.resolve(forceSpawn: true);
      await st.attach(
        EngineClient(baseUrl: endpoint.baseUrl, token: endpoint.token),
      );
    } on EngineLaunchError catch (e) {
      st.markOffline('引擎启动失败：${e.message}');
    } catch (e) {
      st.markOffline('引擎启动失败：$e');
    }
  }

  /// 验收截图用：`--page=library` / 环境变量 `SNEVOL_PAGE` / 运行目录下
  /// `page.txt` 三者任一指定首屏。都不给就是欢迎页，正常运行行为不变。
  PageKind _initialPage() {
    const map = {
      'welcome': PageKind.welcome,
      'library': PageKind.library,
      'studio': PageKind.studio,
      'blueprint': PageKind.blueprint,
      'settings': PageKind.settings,
      'providers': PageKind.settings,  // 旧名字，截图脚本还在用
    };
    String? want;
    for (final a in Platform.executableArguments) {
      if (a.startsWith('--page=')) {
        want = a.substring(7);
        break;
      }
    }
    want ??= Platform.environment['SNEVOL_PAGE'];
    // 只认显式传入的 --page= 和 SNEVOL_PAGE。
    // 以前还会读磁盘上的 `page.txt`（验收截图用的），但写一次就永久残留，
    // 之后每次启动都直奔写作台 —— 用户看到的就是「怎么没有欢迎页」。
    return map[want] ?? PageKind.welcome;
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;    if (state == null) {
      return MaterialApp(
        title: Brand.name,
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        home: _BootScreen(
          status: _status,
          error: _error,
          busy: _starting,
          onRetry: _boot,
        ),
      );
    }
    return MaterialApp(
      title: Brand.name,
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      home: Builder(builder: (context) {
        // 平板就是 PC：宽到一定程度直接上同一个 Shell —— 同样的四块板、
        // 同样的字号、同样的功能，不另做一套"简化版"。
        final wide = MediaQuery.sizeOf(context).width >= 900;
        return AnimatedBuilder(
          animation: state,
          builder: (context, _) {
            if (_isMobile && wide) {
              // 桌面外壳自己是"贴着窗口边"的；安卓上要先让出状态栏与手势条，
              // 否则标题条会压到通知栏里（那是最早踩过的硬要求）。
              return SafeArea(
                top: true,
                bottom: true,
                child: Shell(
                  state: state,
                  onRevive: _revive,
                  initialPage: PageKind.studio,
                  windowControls: false,
                ),
              );
            }
            if (_isMobile) {
              return MobileShell(state: state, onRevive: _revive);
            }
            return Shell(
              state: state,
              onRevive: _revive,
              initialPage: _initialPage(),
            );
          },
        );
      }),
    );
  }
}

/// 启动页：拉引擎最多要几秒，给用户看见发生了什么，失败时把原因说清楚。
class _BootScreen extends StatelessWidget {
  const _BootScreen({
    required this.status,
    required this.error,
    required this.busy,
    required this.onRetry,
  });

  final String status;
  final EngineLaunchError? error;
  final bool busy;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: T.bg,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 46,
                  height: 46,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [T.accent, T.accentDim],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: const Text(
                    Brand.seal,
                    style: TextStyle(
                      fontFamily: 'MaShanZheng',
                      fontFamilyFallback: ['KaiTi', '楷体', 'SimSun'],
                      fontSize: 25,
                      height: 1.0,
                      color: T.onAccent,
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Text(Brand.name, style: InkTitle.style(24)),
                const SizedBox(height: 8),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (busy) ...[
                      const SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: T.accent,
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Text(status, style: ui(11.5, color: T.textFaint)),
                  ],
                ),
                if (error != null) ...[
                  const SizedBox(height: 18),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: T.red.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(T.radiusSm),
                      border: Border.all(color: T.red.withValues(alpha: 0.35)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          error!.message,
                          style: ui(12, color: T.red, weight: FontWeight.w600),
                        ),
                        if (error!.detail.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            error!.detail,
                            style: ui(10.5, color: T.textDim, height: 1.6),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  OutlinedButton(
                    onPressed: busy ? null : () => onRetry(),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: T.accent,
                      side: const BorderSide(color: T.borderStrong),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(T.radiusSm),
                      ),
                    ),
                    child: Text('重试', style: ui(12, color: T.accent)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
