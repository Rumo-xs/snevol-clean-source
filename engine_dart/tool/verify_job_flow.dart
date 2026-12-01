// 端到端验收：任务台账真的能在「运行中途」与「重启后」把现场交出来。
//
// 跑法：dart run tool/verify_job_flow.dart
// 不联网、不花钱：用假 SSE 事件驱动引擎的台账层。
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent_jobs.dart';
import '../lib/src/paths.dart';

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
  final dir = Directory.systemTemp.createTempSync('job_flow_');
  try {
    Paths.homeOverride = dir.path;
    final store = AgentJobStore(Paths.home);

    // 模拟一轮任务的中途：start → 几步 → 还在跑
    final job = store.start('p1', '写第28章，3000字', model: 'ds-v4');
    for (final ev in [
      {'type': 'route', 'hint': 'write · 接着写'},
      {'type': 'tool_call', 'name': 'read_chapter', 'args': {'chapter_id': 'ch028'}},
      {
        'type': 'tool_result',
        'name': 'write_chapter',
        'preview': 'ch028 写入 14015 字',
        'chars': 14015
      },
    ]) {
      store.step(job, ev);
    }

    // 「切界面」= 前端重新查台账
    final mid = store.active('p1');
    check('中途能查到活跃任务', mid != null);
    check('拿到原始指令', mid!.instruction.contains('第28章'));
    check('拿到已做步骤', mid.steps.length == 3, '${mid.steps.length}');
    // 面板读 preview —— 不是 detail
    check('拿到最后那一步的结果',
        mid.steps.last['preview'].toString().contains('14015 字'));
    check('route 的 hint 原样保留',
        mid.steps.first['hint'] == 'write · 接着写');
    check('tool_call 的 args 原样保留',
        (mid.steps[1]['args'] as Map)['chapter_id'] == 'ch028');
    check('仍是 running', mid.status == 'running');

    // 「重启界面」= 新 store 实例 + recover
    final after = AgentJobStore(Paths.home);
    check('recover 标记中断', after.recover() == 1);
    final resumed = after.load('p1', job.id)!;
    check('重启后状态可见', resumed.status == 'interrupted');
    check('重启后步骤没丢', resumed.steps.length == 3);
    check('重启后不再假装运行中', after.active('p1') == null);
    check('中断原因说清了', resumed.stop.contains('重启'));

    // 前端拿到 activeView 就能直接喂给 AgentEvent.fromJson
    final view = jsonEncode(resumed.activeView);
    final parsed = jsonDecode(view) as Map;
    check('activeView 可序列化', parsed['instruction'] == '写第28章，3000字');
    check('activeView steps 是数组', parsed['steps'] is List);
    check('activeView 每步有 type',
        ((parsed['steps'] as List).first as Map)['type'] != null);
  } finally {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  if (_fails.isEmpty) {
    print('任务现场恢复：$_pass/$_pass 通过');
    exit(0);
  }
  print('任务现场恢复：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
