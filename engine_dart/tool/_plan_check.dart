// 临时校验：自我计划的判据是不是真的会触发。
//
// 纯逻辑，不联网。跑法：
//   dart run tool/_plan_check.dart
import 'dart:io';

import '../lib/src/run_ledger.dart';
import '../lib/src/self_plan.dart';

int pass = 0;
final fails = <String>[];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    pass++;
  } else {
    fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void main() {
  // 1) 没有计划、连动几手 → 应该被催
  final a = RunLedger();
  a.toolCalls = 3;
  check('3 次工具后催计划', a.planNudge != null);
  a.toolCalls = 4;
  check('第 4 次不重复催', a.planNudge == null);

  // 2) 写下计划后不再催
  a.setPlan([
    PlanStep('确认 ch006 结尾停在哪', 'done'),
    PlanStep('补完最后两段', 'doing'),
    PlanStep('给结论', 'todo'),
  ], toolCalls: 4);
  check('有 plan 后不再催', a.planNudge == null);
  check('board 带进度', a.plan!.board().contains('1/3'));
  check('board 标出当前步', a.plan!.board().contains('补完最后两段'));

  // 3) 台账投影必须把计划放在最前面（模型第一眼看到的是「还剩几步」）
  final desc = a.describe(step: 5);
  check('describe 顶部是计划', desc.startsWith('【计划'), desc.split('\n').first);

  // 4) 全 done → 收尾信号
  a.setPlan([
    PlanStep('确认 ch006 结尾停在哪', 'done'),
    PlanStep('补完最后两段', 'done'),
    PlanStep('给结论', 'doing'),
  ], toolCalls: 6);
  check('未收官时不判空转', !a.planDoneButWorking);
  a.setPlan([
    PlanStep('确认 ch006 结尾停在哪', 'done'),
    PlanStep('补完最后两段', 'done'),
    PlanStep('给结论', 'done'),
  ], toolCalls: 7);
  check('全部完成时 board 明说给结论',
      a.plan!.board().contains('全部步骤已完成'));
  check('刚完成不立刻判空转（还要落库拿回执）', !a.planDoneButWorking);
  a.toolCalls = 11; // 完成后又动了 4 次
  check('完成后还继续动 4 次 → 判空转', !a.planDoneButWorking);
  a.toolCalls = 12; // 5 次
  check('完成后还继续动 5 次 → 判空转', a.planDoneButWorking);

  // 5) dropped 也算「有结论」，不能因为一步放弃就永远不收官
  a.setPlan([
    PlanStep('改 ch006', 'done'),
    PlanStep('改 ch009', 'dropped'),
  ], toolCalls: 3);
  check('dropped 计入已收', a.plan!.allSettled);

  // 6) 落盘形状（runs/*.jsonl 的 plan 行）能被读回
  final j = a.plan!.toJson();
  final back = SelfPlan.fromJson(j['steps']);
  check('plan JSON 往返', back != null && back.total == 2, '$j');

  stdout.writeln('\n通过 $pass 项');
  for (final f in fails) {
    stdout.writeln('  ✗ $f');
  }
  if (fails.isNotEmpty) exit(1);
}
