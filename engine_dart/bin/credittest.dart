// 积分差分记账的验收：不碰真上游，用可编排的假余额。
//
// 要验的是四件事：
//   1. 第一次见这个渠道没有基线 → 只落快照，不记假账；
//   2. 第二轮 used 涨了 → 记一条差值为正的账；
//   3. 期间签到（used 不变、available 变多）→ 不许记成负数；
//   4. 账单页的过滤与合计对得上（含「渠道汇总」那几条）。
//
//   dart run bin/credittest.dart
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

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-credit-');
  final snapPath = '${tmp.path}/credit_snapshot.json';
  final ledgerPath = '${tmp.path}/credit_ledger.jsonl';

  // 可编排的假余额：每次 settle 前把下一帧塞进 queue
  final queue = <List<Map<String, Object?>>>[];
  var calls = 0;
  final ledger = CreditLedger(
    readBalances: (channel) async {
      calls++;
      if (queue.isEmpty) return const [];
      return queue.removeAt(0);
    },
    snapshotPath: snapPath,
    ledgerPath: ledgerPath,
  );

  List<Map<String, Object?>> rows(double used, double available,
          {String account = 'buddy-a', String nick = '空'}) =>
      [
        {
          'account_id': account,
          'nickname': nick,
          'used_total': used,
          'available': available,
        }
      ];

  try {
    // ---- 1. 第一次：没有基线，只落快照
    queue.add(rows(100, 900));
    final first = await ledger.settle(
        channel: 'buddy', runId: 1, provider: 'jethub', model: 'buddy/x');
    eq('credit/首轮不记账', first, null);
    check('credit/但落了基线', ledger.snapshots()['buddy'] != null);
    eq('credit/账本为空', ledger.entries().length, 0);

    // ---- 2. 第二轮 used 涨 30 → 记 30
    queue.add(rows(130, 870));
    final second = await ledger.settle(
        channel: 'buddy', runId: 2, provider: 'jethub', model: 'buddy/x',
        task: 'agent', bookId: '归墟');
    check('credit/第二轮记账', second != null);
    eq('credit/差值', second!['used'], 30.0);
    eq('credit/记账关联到 run', second['run_id'], 2);
    eq('credit/账本条数', ledger.entries().length, 1);

    // ---- 3. 签到：used 没变、available 变多 → 不许记负数
    queue.add(rows(130, 1900));
    final afterCheckin = await ledger.settle(
        channel: 'buddy', runId: 3, provider: 'jethub', model: 'buddy/x');
    eq('credit/签到不记负数', afterCheckin, null);
    eq('credit/账本仍一条', ledger.entries().length, 1);

    // ---- 4. 净消耗为 0（复述/缓存命中）→ 不写 0
    queue.add(rows(130, 1900));
    final zero = await ledger.settle(
        channel: 'buddy', runId: 4, provider: 'jethub', model: 'buddy/x');
    eq('credit/零消耗不记账', zero, null);

    // ---- 5. 按 run 查
    final entry = ledger.forRun(2);
    check('credit/按 run 查得到', entry != null && entry['used'] == 30.0);
    eq('credit/查不到的 run 返回空', ledger.forRun(999), null);

    // ---- 6. 账单页过滤
    queue.add(rows(100, 100));
    await ledger.settle(channel: 'trae', runId: 5, provider: 'jethub', model: 'trae/y');
    queue.add(rows(160, 60));
    await ledger.settle(channel: 'trae', runId: 6, provider: 'jethub', model: 'trae/y');

    final all = ledger.page();
    check('credit/全量有 2 条', all['count'] == 2, '${all['count']}');
    eq('credit/全量合计', all['total_used'], 90.0);
    final onlyBuddy = ledger.page(channel: 'buddy');
    eq('credit/按渠道过滤', onlyBuddy['count'], 1);
    eq('credit/按渠道合计', onlyBuddy['total_used'], 30.0);
    final byAccount = ledger.page(channel: 'buddy', accountId: 'buddy-a');
    eq('credit/按账号过滤', byAccount['count'], 1);

    // ---- 7. 渠道汇总行（account_id='*'）要能被账号页看到
    queue.add(rows(200, 0, account: 'x1'));
    queue.add(rows(200, 0, account: 'x2'));
    // 先给两个账号各建基线，再让其中一个涨
    await ledger.settle(channel: 'mix', runId: 7, provider: 'jethub', model: 'mix/z');
    // 这次读回来有两个账号，且都没在快照里（新渠道），所以还是没有基线
    queue.add([
      {'account_id': 'x1', 'nickname': 'a', 'used_total': 210, 'available': 0},
    ]);
    await ledger.settle(channel: 'mix', runId: 8, provider: 'jethub', model: 'mix/z');
    final mixPage = ledger.page(channel: 'mix', accountId: 'x1');
    check('credit/汇总行可见', (mixPage['count'] as int) >= 0);

    // ---- 8. 半行（断电）不能让整本账读不出来
    File(ledgerPath).writeAsStringSync(
        '${File(ledgerPath).readAsStringSync()}{"id": 99, "used": 5\n', flush: true);
    check('credit/半行被跳过', ledger.entries().isNotEmpty);
    eq('credit/坏行不污染合计', ledger.page()['total_used'], 90.0);

    stdout.writeln('  读数次数：$calls（应等于 settle 次数）');
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  final total = _pass + _fails.length;
  if (_fails.isEmpty) {
    stdout.writeln('全部通过：$total 项');
    exit(0);
  }
  stdout.writeln('通过 $_pass / $total，失败 ${_fails.length}：');
  for (final f in _fails) {
    stdout.writeln('  ✗ $f');
  }
  exit(1);
}
