// 修 qoder 通道的 ENOENT：补全 wasm 到两处 + 重启两个网关进程。
//
// 跑法：dart run tool/fix_qoder_wasm.dart
//
// 为什么两个都要处理（2026-11-20 实测）：
// - 引擎的 `jethub` provider 指向 **8399** = `<HARNESS_ROOT>/1/jethub/jethub.exe`（SEA）；
//   SEA 的 `__filename` 是 exe 路径 → wasm 在 `<jethub 根>/qoder-auth-wasm.wasm`。
// - `JetHubHost` 管理 **8471 RPC / 8472 OpenAI** = `node build/main.cjs`；
//   node 的 `__filename` 在 build/ → wasm 在 `<jethub 根>/build/qoder-auth-wasm.wasm`。
// - wasm 加载失败被进程缓存：进程启动早于补文件就一直 ENOENT。
//   上次只重启了 8472，8399 还在用 12:19 的旧状态 —— 这就是"补了还报错"的原因。
//
// 这个脚本**只重启监听 8399/8471/8472 且命令行指向 jethub 的进程**，
// 不碰 node/WorkBuddy 自己的其它进程。重启后由宿主自己拉起（或提示手工）。
import 'dart:io';

import '../lib/src/gateway_probe.dart';

const sourceCandidates = [
  '<HARNESS_ROOT>/1/lib/qoder-auth-wasm.wasm',
  '<HARNESS_ROOT>/1/src/qoder-auth-wasm.wasm',
];

void main(List<String> args) async {
  final probe = GatewayProbe();
  final apply = args.contains('--apply');

  print(await probe.diagnose());
  print('');

  final src = sourceCandidates.map(File.new).firstWhere(
        (f) => f.existsSync(),
        orElse: () => File(sourceCandidates.first),
      );
  if (!src.existsSync()) {
    print('✗ 找不到 wasm 源文件：${sourceCandidates.join(' / ')}');
    exit(2);
  }

  for (final dstPath in probe.wasmPaths) {
    final dst = File(dstPath);
    final need = !dst.existsSync() ||
        dst.lengthSync() != src.lengthSync() ||
        dst.lastModifiedSync().isBefore(src.lastModifiedSync());
    if (!need) {
      print('= 已有：$dstPath');
      continue;
    }
    if (!apply) {
      print('将复制：${src.path} → $dstPath');
      continue;
    }
    dst.parent.createSync(recursive: true);
    src.copySync(dst.path);
    print('✓ 已复制：$dstPath');
  }

  if (!apply) {
    print('\n这是预览。确认后加 --apply 执行复制并重启网关。');
    exit(0);
  }

  // 只重启目标网关进程：按端口找 pid，再核对 exe 确实属于 jethub。
  final gw = await probe.listeningGateways();
  for (final e in gw.entries) {
    final pid = e.value.$1;
    final ok = await _isJethubProcess(pid);
    if (!ok) {
      print('= 跳过 pid=$pid（端口 ${e.key} 不属于 jethub）');
      continue;
    }
    final r = await Process.run('taskkill', ['/PID', '$pid', '/F'],
        runInShell: true);
    print('${r.exitCode == 0 ? '✓' : '!'} 停止网关 pid=$pid（端口 ${e.key}）');
  }

  print('\n网关已停止。重新启动方式：');
  print('  8399（SEA，引擎要走它）：<HARNESS_ROOT>/1/jethub/jethub.exe');
  print('  8471/8472（node）：<HARNESS_ROOT>/1/jethub/start.bat 或 node build/main.cjs');
  print('重启后可用 `dart run tool/_gw_probe_tmp.dart` 之类调用 GatewayProbe().diagnose() 复核。');
}

Future<bool> _isJethubProcess(int pid) async {
  try {
    final r = await Process.run(
      'powershell',
      [
        '-NoProfile',
        '-Command',
        "(Get-CimInstance Win32_Process -Filter 'ProcessId=$pid').CommandLine"
      ],
      runInShell: true,
    );
    final cmd = '${r.stdout}'.toLowerCase();
    return cmd.contains('jethub');
  } catch (_) {
    return false;
  }
}
