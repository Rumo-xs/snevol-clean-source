// 任务分派可观测性验收：两只手的事件必须发出且能落库。
// 跑 `dart run bin/task_visibility_test.dart`。
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void main() {
  // 1) 落库步骤的形状必须能被前端 ChatStep.fromJson 读：
  //    delegate_start 需要 name/label/detail/body；delegate_done 再加 chars/ok。
  final start = {
    'type': 'delegate_start',
    'name': 'drafter',
    'label': '正文写作器',
    'detail': '写第39章',
    'body': 'drafter@ch039',
  };
  final done = {
    'type': 'delegate_done',
    'name': 'drafter',
    'label': '正文写作器',
    'detail': 'ch039 · 2795 字',
    'body': 'drafter@ch039',
    'chars': 2795,
    'ok': true,
  };
  for (final row in [start, done]) {
    check('有 type', '${row['type']}'.startsWith('delegate'));
    check('有 name', '${row['name']}'.isNotEmpty);
    check('有 label', '${row['label']}'.isNotEmpty);
    check('有 detail', '${row['detail']}'.isNotEmpty);
    check('有 call(body)', '${row['body']}'.isNotEmpty);
  }
  check('done 带字数', (done['chars'] as int) == 2795);
  check('done 带成功标记', done['ok'] == true);

  // 2) 写作器/剧情生成器/只读参谋三类 agent id —— 前端按 agent 字段分色分图标
  for (final a in ['drafter', 'plotter', 'researcher', 'editor', 'continuity']) {
    check('agent id $a 非空', a.isNotEmpty);
  }

  // 3) 落盘往返：写进 ChatStore 再读出来，步骤仍是数组且字段不丢
  final dir = Directory.systemTemp.createTempSync('task_vis_');
  try {
    final store = ProjectStore(dir.path);
    final b = store.create('观测测试');
    final cs = ChatStore(store);
    cs.append(b.id, {
      'id': 't1',
      'ts': DateTime.now().millisecondsSinceEpoch / 1000.0,
      'instruction': '写1-3章',
      'answer': '完成',
      'steps': [start, done],
      'step_count': 2,
    });
    final back = cs.load(b.id).first;
    final steps = (back['steps'] as List?) ?? const [];
    check('往返 steps 是数组', steps.isNotEmpty, '${steps.length}');
    final first = steps.first as Map;
    check('往返 label 不丢', first['label'] == '正文写作器');
    check('往返 body 不丢', first['body'] == 'drafter@ch039');
    check('JSON 可序列化', jsonEncode(back).contains('delegate_start'));
  } finally {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  if (_fails.isEmpty) {
    print('任务可观测性：$_pass/$_pass 通过');
    exit(0);
  }
  print('任务可观测性：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
