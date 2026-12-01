// 进程级任务台账验收。跑 `dart run bin/job_ledger_test.dart`。
//
// 钉的是「切界面 / 重启界面，任务现场就没了」这件事：
//   1. 开始 → 步骤 → 结束，全程落盘，不靠内存
//   2. 重启后遗留的 running 必须变成 interrupted，不能假装还在跑
//   3. 步骤明细必须和前端 ChatStep 同形状（type/name/detail/chars/ok）
//   4. 已落库轮次的 steps 是数组而不是数字（前端按 List 读）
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
  final dir = Directory.systemTemp.createTempSync('job_ledger_');
  try {
    final store = AgentJobStore(dir.path);

    // ---- 1. 生命周期 ----
    final job = store.start('p1', '写1-5章', model: 'ds-v4');
    check('start 状态 running', job.status == 'running');
    check('start 有 id', job.id.isNotEmpty);
    check('落盘能读回', store.load('p1', job.id) != null);
    check('active 找得到', store.active('p1')?.id == job.id);

    store.step(job, {
      'type': 'tool_call',
      'name': 'read_chapter',
      'detail': 'ch001',
      'chars': 0,
    });
    store.step(job, {
      'type': 'tool_result',
      'name': 'write_chapter',
      'preview': 'ch001 写入 3200 字',
      'chars': 3200,
    });
    var back = store.load('p1', job.id)!;
    check('步骤数 2', back.steps.length == 2, '${back.steps.length}');
    check('步骤形状有 type', back.steps.first['type'] == 'tool_call');
    // 面板的 `_toolResult()` 读 `preview`，不读 `detail` —— 字段必须对齐
    check('preview 保留原文',
        back.steps.last['preview'] == 'ch001 写入 3200 字',
        '${back.steps.last['preview']}');
    check('active 视图带步骤',
        (back.activeView['steps'] as List).length == 2);

    job.status = 'done';
    job.result = '五章写完';
    store.save(job);
    check('done 后不再 active', store.active('p1') == null);
    check('结果落盘', store.load('p1', job.id)!.result == '五章写完');
    check('列表按时间倒序', store.list('p1').first.id == job.id);

    // ---- 2. 重启恢复 ----
    final stale = store.start('p1', '上一轮没写完');
    store.step(stale, {'type': 'thinking', 'name': '', 'detail': '想了一半'});
    check('遗留任务仍 running', store.active('p1')?.id == stale.id);

    // 新建 store 实例 = 模拟引擎重启
    final restarted = AgentJobStore(dir.path);
    final n = restarted.recover();
    check('recover 标记了 1 个', n == 1, '$n');
    final after = restarted.load('p1', stale.id)!;
    check('遗留变成 interrupted', after.status == 'interrupted', after.status);
    check('中断原因可见', after.stop.contains('重启'), after.stop);
    check('中断后不再 active', restarted.active('p1') == null);
    check('中断的步骤保留', after.steps.length == 1);

    // 再 recover 一次不能重复标记
    check('recover 幂等', restarted.recover() == 0);

    // ---- 3. 目录隔离 ----
    final other = store.start('p2', '另一本书');
    check('不同书互不干扰', store.active('p2')?.id == other.id);
    check('p1 仍无 active', store.active('p1') == null);
    check('p1 历史 2 条', store.list('p1').length == 2);

    // ---- 4. 200 步上限 ----
    final big = store.start('p1', '长任务');
    for (var i = 0; i < 250; i++) {
      store.step(big, {'type': 'thinking', 'name': '', 'detail': '$i'});
    }
    check('步骤上限 200', store.load('p1', big.id)!.steps.length == 200);
  } finally {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  if (_fails.isEmpty) {
    print('任务台账：$_pass/$_pass 通过');
    exit(0);
  }
  print('任务台账：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
