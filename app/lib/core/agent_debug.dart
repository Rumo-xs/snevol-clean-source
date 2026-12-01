/// 正在跑的 Agent 任务为什么会"消失"——取证用。
///
/// 这个文件只在**状态发生关键变化**时写一行（起跑 / 取消 / 收尾 / 清空），
/// 一天下来也就几十行，不会拖慢 IO。GUI 进程没有控制台，`debugPrint` 看不见，
/// 所以直接追加到 `<home>/logs/agent-state.log`，出问题时把最后几十行发出来即可。
library;

import 'dart:io';

import 'local_engine.dart';

String? _cachedPath;
int _written = 0;

/// 记一条状态变更。**不要放进每帧路径**，只放在状态迁移处。
void agentTrace(String tag, String detail) {
  try {
    _cachedPath ??= () {
      // 放在书库旁边（`<home>/project/../_agent-state.log` 不好找），
      // 直接用书库根：用户打开 project 目录就能看到这一个文件。
      final root = LocalEngineHost.projectsRoot;
      final base = root.isEmpty ? Directory.systemTemp.path : root;
      return '${base.replaceAll('\\', '/')}/_agent-state.log';
    }();
    final ts = DateTime.now().toIso8601String().substring(11, 23);
    File(_cachedPath!).writeAsStringSync(
      '$ts [$tag] $detail\n',
      mode: FileMode.append,
      flush: true,
    );
    // 单文件别无限长：超过 4000 行截掉前半
    if (++_written % 200 == 0) _trim();
  } catch (_) {
    // 取证失败不能影响写作
  }
}

void _trim() {
  try {
    final f = File(_cachedPath!);
    final lines = f.readAsLinesSync();
    if (lines.length <= 4000) return;
    f.writeAsStringSync('${lines.sublist(lines.length - 2000).join('\n')}\n');
  } catch (_) {
    // 日志设施自身的清理失败：绝不能再抛，否则记日志会把主流程带崩
  }
}
