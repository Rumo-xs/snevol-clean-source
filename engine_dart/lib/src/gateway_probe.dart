/// JetHub 通道依赖自检与修复提示。
///
/// 2026-11-20 的完整故障链：
/// - 引擎的 `jethub` provider 指向 **8399**（`<HARNESS_ROOT>/1/jethub/jethub.exe`，SEA 版），
///   而 `JetHubHost` 管理的是 **8471 RPC / 8472 OpenAI 网关**（另一个 node 进程）。
///   **这是两个独立网关**，只重启 8472 那个没用。
/// - SEA 版 `__filename` 是 exe 路径 → wasm 解析到 `<jethub 根>/qoder-auth-wasm.wasm`；
///   node 版 `__filename` 是 `build/main.cjs` → 解析到 `<jethub 根>/build/...`。
///   **两处都要有文件**。
/// - wasm 加载失败会被进程缓存：进程启动早于补文件，就一直报 ENOENT。
///
/// 这个模块只做**只读诊断 + 说清该重启谁**，不擅自杀用户的服务进程。
library;

import 'dart:io';

import 'paths.dart';


class GatewayProbe {
  GatewayProbe({this.root = '<HARNESS_ROOT>/1/jethub'});

  final String root;

  /// 两处 wasm 路径（SEA exe 与 node 入口各一处）。
  List<String> get wasmPaths => [
        joinPath([root, 'qoder-auth-wasm.wasm']),
        joinPath([root, 'build', 'qoder-auth-wasm.wasm']),
      ];

  /// 网关进程（8399 = SEA exe，8471/8472 = node）。
  ///
  /// 返回 `端口 → (pid, 进程启动时间)`。Windows 下用 netstat + tasklist 的
  /// 轻量组合；读不到就返回空，不猜。
  Future<Map<int, (int, DateTime)>> listeningGateways() async {
    final out = <int, (int, DateTime)>{};
    try {
      final r = await Process.run('netstat', ['-ano'], runInShell: true);
      final re = RegExp(r'127\.0\.0\.1:(\d+)\s+[^\s]+\s+LISTENING\s+(\d+)');
      for (final m in re.allMatches('${r.stdout}')) {
        final port = int.tryParse(m.group(1) ?? '') ?? 0;
        final pid = int.tryParse(m.group(2) ?? '') ?? 0;
        if (port == 0 || pid == 0) continue;
        if (port != 8399 && port != 8471 && port != 8472) continue;
        final t = await _processStart(pid);
        if (t != null) out[port] = (pid, t);
      }
    } catch (_) {}
    return out;
  }

  Future<DateTime?> _processStart(int pid) async {
    try {
      final r = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-Command',
          "(Get-Process -Id $pid -ErrorAction SilentlyContinue).StartTime.ToString('o')"
        ],
        runInShell: true,
      );
      final s = '${r.stdout}'.trim();
      if (s.isEmpty) return null;
      return DateTime.tryParse(s)?.toLocal();
    } catch (_) {
      return null;
    }
  }

  /// 诊断结果：**只看得见的事实**，不给"可能是别的"这种废话。
  Future<String> diagnose() async {
    final buf = StringBuffer()..writeln('JetHub 通道自检');
    final newestFile = _newestWasm();
    if (newestFile == null) {
      buf.writeln('✗ 两处都没找到 qoder-auth-wasm.wasm：'
          '${wasmPaths.join(' / ')}');
    } else {
      buf.writeln('✓ wasm 存在，最近修改 ${newestFile.$2}');
    }
    final gw = await listeningGateways();
    if (gw.isEmpty) {
      buf.writeln('! 没发现 8399 / 8471 / 8472 监听中的网关');
    }
    for (final e in gw.entries) {
      final stale = newestFile != null && e.value.$2.isBefore(newestFile.$2);
      buf.writeln('${e.key}: pid=${e.value.$1} 启动=${e.value.$2}'
          '${stale ? ' ← 早于 wasm，进程内很可能缓存了失败' : ''}');
    }
    // **provider 指向的端口没活 = 后面每一次模型调用都会失败**。
    // 必须在这里点明，否则用户看到的是"某个模型坏了"或"运行莫名停止"。
    final jethub = _jethubBaseUrl();
    if (jethub != null && !gw.containsKey(jethub)) {
      buf.writeln('✗ provider 指向的网关端口 $jethub 没有监听 —— '
          '所有 jethub 模型都会连不上。把它起来再发指令。');
    }
    if (gw.containsKey(8399)) {
      buf.writeln('→ 引擎的 jethub provider 走 8399（SEA exe）。'
          '这个进程和 8471/8472 的 node 网关是两个独立进程，'
          '只重启界面/8472 没用；要重启 8399 的 jethub.exe。');
    }
    return buf.toString().trimRight();
  }

  /// 引擎实际会连的 jethub 网关端口（来自 providers/jethub.json 的 base_url）。
  int? _jethubBaseUrl() {
    for (final dir in ['<APP_ROOT>/.runtime/providers', '<APP_ROOT>/engine/providers']) {
      final f = File(joinPath([dir, 'jethub.json']));
      if (!f.existsSync()) continue;
      try {
        final m = RegExp(r'127\.0\.0\.1:(\d+)')
            .firstMatch(f.readAsStringSync());
        final p = int.tryParse(m?.group(1) ?? '');
        if (p != null) return p;
      } catch (_) {}
    }
    return null;
  }

  (File, DateTime)? _newestWasm() {
    (File, DateTime)? best;
    for (final p in wasmPaths) {
      final f = File(p);
      if (!f.existsSync()) continue;
      final t = f.lastModifiedSync();
      if (best == null || t.isAfter(best.$2)) best = (f, t);
    }
    return best;
  }
}
