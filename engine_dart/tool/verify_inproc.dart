// **进程内引擎**冒烟：debug 版双击 exe 走的就是这条路，要确认它起得来。
//
// 为什么要单独验这一条：`start.bat` → `dev.py` 会拉起 **Python 引擎**并把
// `SNEVOL_PORT` 塞给界面，界面于是走 HTTP 去连 Python —— 那条路上看不到任何
// Dart 侧的新东西（剧情程式、导演工具面都不在 Python 里）。
// 双击 exe（不带环境变量）才是进程内 Dart 引擎。
//
// 这里按 `LocalEngineHost.ensure()` 的同一套 override 复现：
//   home     = <repo>/.runtime        （密钥、prefs、provider 覆盖都在这）
//   projects = <repo>/project         （exe 同级书库）
//   assets   = <repo>/engine          （内置厂商声明）
// 然后只做三件事：/health、/v1/prefs、提示词能不能取到 sys.plot。
//
// 跑法：dart run tool/verify_inproc.dart
import 'dart:io';

// LocalEngine 是 http_api.dart 的 part（local_bridge.dart），只能从宿主库导入
import '../lib/src/http_api.dart' show EngineServer, LocalEngine;
import '../lib/src/paths.dart';
import '../lib/src/prompt_store.dart';
import '../lib/src/store.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

Future<void> main() async {
  final repo = Directory.current.path.replaceAll('\\', '/');
  // engine_dart/ 下跑时，仓库根是上一级
  final root = repo.endsWith('/engine_dart')
      ? repo.substring(0, repo.length - '/engine_dart'.length)
      : repo;

  Paths.homeOverride = '$root/.runtime';
  Paths.projectsOverride = '$root/project';
  Paths.assetsRoot = '$root/engine';
  Paths.ensureDirs();

  check('运行态目录存在', Directory(Paths.home).existsSync(), Paths.home);
  check('书库目录存在', Directory(Paths.projects).existsSync(), Paths.projects);

  EngineServer server;
  try {
    // autoStartJethub: 冒烟不需要拉起 node 宿主，省掉一个后台进程
    server = EngineServer(
      token: '',
      // 和界面一致：书库走 v2 目录格式
      store: ProjectStoreV2(Paths.projects),
      autoStartJethub: false,
    );
  } catch (e) {
    print('✗ 引擎构造失败：$e');
    exit(2);
  }
  final engine = LocalEngine(server);

  try {
    final health = await engine.call('GET', '/health');
    check('/health 通', health != null, '$health');
  } catch (e) {
    check('/health 通', false, '$e');
  }

  try {
    final prefs = await engine.call('GET', '/v1/prefs');
    check('/v1/prefs 通', prefs is Map, '$prefs');
  } catch (e) {
    // prefs 不影响这次验收，但要说清是"没通"而不是"没测"
    check('/v1/prefs 通', false, '$e');
  }

  // 提示词：进程内引擎按 assetsRoot 找，缺 plot.json 时 plan_plot 会直接报错
  for (final slot in ['sys.plot', 'usr.plot.unit', 'sys.agent']) {
    var got = '';
    try {
      got = PromptStore.instance.get(slot);
    } catch (e) {
      got = '';
    }
    check('提示词可取 $slot', got.isNotEmpty, got.isEmpty ? '取不到' : '${got.length} 字');
  }

  // 工具面：导演面不能把专项带进去
  final agentPrompt = PromptStore.instance.get('sys.agent');
  check('sys.agent 含「两只手」', agentPrompt.contains('两只干活的手'));

  if (_fails.isEmpty) {
    print('进程内引擎：$_pass/$_pass 通过（home=${Paths.home}）');
    exit(0);
  }
  print('进程内引擎：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
