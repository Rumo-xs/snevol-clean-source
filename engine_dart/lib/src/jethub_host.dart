/// JetHub 宿主的启动与密钥同步。
///
/// 宿主是个 node 程序（JetHub 自己的实现，不在本仓库）。本软件要做的只有：
/// 找到它、拉起来、等它就绪、把网关密钥同步进来 —— 这些都用 Dart 写。
///
/// 与 Python 版同一套约定：
///   - 端口：RPC 8471 / 网关 8472，可用环境变量改；
///   - 环境：`JETHUB_PORT` / `DSH_OPENAI_GATEWAY_ENABLED=1` / `DSH_OPENAI_GATEWAY_PORT`；
///   - 目录：`SNEVOL_JETHUB_ROOT` → 仓库内 `jethub/` → 运行态 `jethub-home.txt`；
///   - node：`SNEVOL_NODE` → PATH → `~/.workbuddy/binaries/node/versions/*/node.exe`。
///
/// 为什么必须自己起：进程内引擎没有 Python 那个 sidecar 线程。少了这段，
/// 纯 Dart 模式下设置页永远显示「宿主未启动」。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'jethub.dart';
import 'llm.dart';
import 'paths.dart';
import 'textio.dart' as textio;

class JetHubHost {
  JetHubHost._();

  static const int rpcPort = 8471;
  static const int gwPort = 8472;

  static Process? _process;
  static bool _started = false;
  static String _lastNote = '';

  static String get lastNote => _lastNote;

  static bool get running => _process != null;

  /// 宿主根目录：环境变量 → 仓库内 → 固定 harness 目录。
  static String? root() {
    final env = Platform.environment['SNEVOL_JETHUB_ROOT']?.trim() ?? '';
    if (env.isNotEmpty) return env;
    final repo = joinPath([Paths.engineRoot, '..', 'jethub']);
    if (Directory(joinPath([repo, 'data'])).existsSync() ||
        File(joinPath([repo, 'build', 'main.cjs'])).existsSync()) {
      return repo;
    }
    // 开发机上宿主常装在仓库外面。**路径不写进源码** ——
    // 写进去就等于把某台机器的目录结构固化成产品的一部分。
    // 约定：运行态目录下放一个 `jethub-home.txt`，一行路径。
    final hintFile = File(joinPath([Paths.home, 'jethub-home.txt']));
    if (hintFile.existsSync()) {
      final hint = textio.readText(hintFile).trim();
      if (hint.isNotEmpty && Directory(hint).existsSync()) return hint;
    }
    return null;
  }

  static String? nodeExe() {
    final env = Platform.environment['SNEVOL_NODE']?.trim() ?? '';
    if (env.isNotEmpty) return env;
    // PATH 里找
    final pathEnv = Platform.environment['PATH'] ?? '';
    for (final dir in pathEnv.split(';')) {
      if (dir.trim().isEmpty) continue;
      final exe = File(joinPath([dir.trim(), 'node.exe']));
      if (exe.existsSync()) return exe.path;
    }
    // WorkBuddy 托管的 node
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
    final versions = Directory(joinPath([home, '.workbuddy', 'binaries', 'node', 'versions']));
    if (versions.existsSync()) {
      final dirs = versions.listSync().whereType<Directory>().toList()
        ..sort((a, b) => b.path.compareTo(a.path));
      for (final d in dirs) {
        final exe = File(joinPath([d.path, 'node.exe']));
        if (exe.existsSync()) return exe.path;
      }
    }
    return null;
  }

  /// 起（或复用）。**不抛异常**：宿主起不来只是少一块功能，不能拖垮引擎。
  static Future<bool> ensure({Duration timeout = const Duration(seconds: 40)}) async {
    if (_started) return true;
    if (await _portOpen(rpcPort)) {
      _started = true;
      _lastNote = '已复用运行中的宿主';
      return true;
    }

    final base = root();
    final node = nodeExe();
    if (base == null) {
      _lastNote = '找不到 JetHub 宿主目录（可用 SNEVOL_JETHUB_ROOT 指定）';
      return false;
    }
    final bundle = File(joinPath([base, 'build', 'main.cjs']));
    List<String> command;
    String label;
    if (bundle.existsSync() && node != null) {
      command = [node, bundle.path];
      label = 'node+build/main.cjs';
    } else {
      final exe = ['jethub-gw.exe', 'jethub.exe']
          .map((n) => File(joinPath([base, n])))
          .where((f) => f.existsSync())
          .firstOrNull;
      if (exe == null) {
        _lastNote = '在 $base 下找不到可用的宿主（build/main.cjs + node / jethub-gw.exe）';
        return false;
      }
      command = [exe.path];
      label = exe.path.split(RegExp(r'[\\/]')).last;
    }

    try {
      Directory(joinPath([Paths.home, 'logs'])).createSync(recursive: true);
      final logFile = File(joinPath([Paths.home, 'logs', 'jethub.log']));
      final log = logFile.openSync(mode: FileMode.append);
      log.writeStringSync(
          '\n===== ${DateTime.now().toIso8601String()} start $label =====\n');
      log.flushSync();
      _process = await Process.start(
        command.first,
        command.sublist(1),
        workingDirectory: base,
        environment: {
          ...Platform.environment,
          'JETHUB_PORT': '$rpcPort',
          'DSH_OPENAI_GATEWAY_ENABLED': '1',
          'DSH_OPENAI_GATEWAY_PORT': '$gwPort',
        },
        runInShell: false,
      );
      // 用 sink 续写同一个文件：宿主的输出要留档，否则起不来时无从判断
      _process!.stdout.listen((d) => logFile.writeAsBytesSync(d, mode: FileMode.append));
      _process!.stderr.listen((d) => logFile.writeAsBytesSync(d, mode: FileMode.append));
      _process!.exitCode.then((code) {
        _started = false;
        _process = null;
        _lastNote = '宿主已退出（code=$code）';
      });
    } on ProcessException catch (e) {
      _lastNote = '拉起宿主失败：${e.message}';
      return false;
    }

    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await _portOpen(rpcPort)) {
        _started = true;
        _lastNote = '已拉起 $label';
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    _lastNote = '宿主 ${timeout.inSeconds}s 内没起来，详见 logs/jethub.log';
    return false;
  }

  /// 从宿主把网关密钥同步到我们的 key 目录。
  ///
  /// 宿主的密钥是它自己生成的（存在它自己的 data 里）。不取过来的话，
  /// 我们拿 `.runtime` 里那把旧钥匙去打 8472 只会 401 —— 而且界面上看不出原因。
  static Future<String?> syncKey(Registry registry) async {
    try {
      final client = JethubClient(port: rpcPort, timeout: const Duration(seconds: 20));
      final v = await client.call('gateway.getEnabled');
      client.close();
      final apiKey = (v is Map ? v['apiKey'] : null);
      final key = apiKey is Map ? '${apiKey['value'] ?? ''}' : '';
      if (key.isEmpty) return null;
      final dir = Directory(Paths.keyDir)..createSync(recursive: true);
      File(joinPath([dir.path, 'JETHUB_API_KEY.json'])).writeAsStringSync(
        jsonEncode({'ref': 'JETHUB_API_KEY', 'key': key}),
        flush: true,
      );
      registry.reload();
      return key;
    } catch (_) {
      return null;
    }
  }

  /// 探测端口。用「连得上」而不是 HTTP 状态：宿主根路径可能 404，
  /// 但只要能建连接就说明它在监听。
  static Future<bool> _portOpen(int port) async {
    try {
      final socket = await Socket.connect('127.0.0.1', port,
          timeout: const Duration(milliseconds: 600));
      socket.destroy();
      return true;
    } on SocketException {
      return false;
    }
  }

  /// 退出时收掉（引擎进程没了，宿主还在就会占着 8471/8472）。
  static void stop() {
    try {
      _process?.kill();
    } catch (_) {
      // 忽略
    }
    _process = null;
    _started = false;
  }
}

/// 读宿主日志的最后几行，界面/错误提示用得上。
String jetHubLogTail({int lines = 20}) {
  final f = File(joinPath([Paths.home, 'logs', 'jethub.log']));
  if (!f.existsSync()) return '';
  final all = textio.readText(f).split('\n');
  return all.length <= lines ? all.join('\n') : all.sublist(all.length - lines).join('\n');
}
