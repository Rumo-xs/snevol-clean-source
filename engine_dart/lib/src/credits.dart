/// 积分差分记账：一次模型调用记一条账。
///
/// 口径（与 Python 版一致）：订阅包的 `used`（累计已用）是单调递增的，
/// 签到只会新增包、不会把老包的 used 减回去 —— 所以「调用前后的 used 总和之差」
/// 就是这一轮真实消耗。余额差只作兜底（期间签到会让它算出负数）。
///
/// 为什么不是每次调用前都读一次余额：那是两次上游往返，一次 0.5–1s。
/// 这里用「上一次落盘的快照」当基线，调用后读一次、算完更新快照 ——
/// 单次调用只多一次读，而且放在后台，不挡回复。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'textio.dart' as textio;

/// 读某渠道所有账号的余额。生产环境是 JetHub 的 `credits.balances`；
/// 测试可以换成假函数（不然这层没法单测）。
typedef BalanceReader = Future<List<Map<String, Object?>>> Function(String channel);

/// 把宿主的账号余额整理成账本能用的形状（求和用）。
/// 宿主的 `packages` 里每个包有 used/remaining，汇总成一行一账号。
Map<String, Object?> balanceRow(Map a) {
  final balance = (a['balance'] as Map?) ?? const {};
  final pkgs = (balance['packages'] as List?) ?? const [];
  var used = 0.0;
  var remaining = 0.0;
  for (final p in pkgs) {
    if (p is! Map) continue;
    used += (p['used'] as num?)?.toDouble() ?? 0;
    remaining += (p['remaining'] as num?)?.toDouble() ?? 0;
  }
  return {
    'account_id': '${a['accountId'] ?? a['id'] ?? ''}',
    'nickname': '${a['nickname'] ?? ''}',
    'used_total': double.parse(used.toStringAsFixed(4)),
    'available': double.parse(remaining.toStringAsFixed(4)),
  };
}

class CreditLedger {
  CreditLedger({
    required this.readBalances,
    String? snapshotPath,
    String? ledgerPath,
  })  : snapshotPath = snapshotPath ?? joinPath([Paths.data, 'credit_snapshot.json']),
        ledgerPath = ledgerPath ?? joinPath([Paths.data, 'credit_ledger.jsonl']);

  final BalanceReader readBalances;

  /// 每渠道每账号的「上次看到的累计已用」。就是下一轮的基线。
  final String snapshotPath;
  final String ledgerPath;

  // ---------------------------------------------------------------- 快照

  Map<String, Map<String, Object?>> snapshots() {
    final f = File(snapshotPath);
    if (!f.existsSync()) return {};
    final data = textio.readJson(f);
    if (data is! Map) return {};
    return {
      for (final e in data.entries)
        if (e.value is Map)
          '${e.key}': (e.value as Map).map((k, v) => MapEntry('$k', v)),
    };
  }

  void _saveSnapshots(Map<String, Map<String, Object?>> all) {
    final f = File(snapshotPath)..parent.createSync(recursive: true);
    final tmp = File('$snapshotPath.tmp')
      ..writeAsStringSync(jsonEncode(all), flush: true);
    try {
      tmp.renameSync(f.path);
    } on FileSystemException {
      f.writeAsStringSync(jsonEncode(all), flush: true);
    }
  }

  /// 用一次真实读数刷新快照（界面点「刷新积分」时也会走这里）。
  void seed(String channel, List<Map<String, Object?>> rows) {
    if (rows.isEmpty) return;
    final all = snapshots();
    final ch = all.putIfAbsent(channel, () => <String, Object?>{});
    for (final r in rows) {
      final id = '${r['account_id'] ?? r['accountId'] ?? ''}';
      if (id.isEmpty) continue;
      ch[id] = {
        'used': _num(r['used_total'] ?? r['used']) ?? 0,
        'available': _num(r['available']) ?? 0,
        'ts': _now(),
      };
    }
    _saveSnapshots(all);
  }

  // ---------------------------------------------------------------- 结算

  /// 调用结束后结算一次。返回落库的那条账（没有基线/没有净消耗时返回 null）。
  ///
  /// 三种情况不记账，都是刻意的：
  /// - 第一次见这个渠道（没有基线）→ 只落快照；
  /// - 净消耗为 0（复述/缓存命中）→ 不写一堆 0；
  /// - 余额反而涨了（期间签到）→ 记成负数没有意义。
  Future<Map<String, Object?>?> settle({
    required String channel,
    required int runId,
    required String provider,
    required String model,
    String task = '',
    String bookId = '',
    String accountId = '',
    String nickname = '',
  }) async {
    if (channel.isEmpty || runId <= 0) return null;
    final rows = await readBalances(channel);
    if (rows.isEmpty) return null;

    final all = snapshots();
    final ch = all[channel] ?? const <String, Object?>{};

    // 归不到具体账号就按渠道汇总（网关内部选号时就是这样）
    Map<String, Object?>? target;
    if (nickname.isNotEmpty) {
      target = rows.where((r) => '${r['nickname'] ?? ''}' == nickname).firstOrNull;
    }
    if (target == null && accountId.isNotEmpty && accountId != '*') {
      target = rows.where((r) => '${r['account_id'] ?? r['accountId'] ?? ''}' == accountId)
          .firstOrNull;
    }

    double afterUsed;
    double afterAvail;
    String keyAccount;
    String keyNick;
    double? beforeUsed;
    double? beforeAvail;
    if (target != null) {
      keyAccount = '${target['account_id'] ?? target['accountId'] ?? ''}';
      keyNick = '${target['nickname'] ?? ''}';
      afterUsed = _num(target['used_total'] ?? target['used']) ?? 0;
      afterAvail = _num(target['available']) ?? 0;
      final snap = ch[keyAccount];
      if (snap is Map) {
        beforeUsed = _num(snap['used']);
        beforeAvail = _num(snap['available']);
      }
    } else {
      keyAccount = '*';
      keyNick = '$channel 全部账号';
      afterUsed = 0;
      afterAvail = 0;
      var bu = 0.0;
      var ba = 0.0;
      var haveUsed = false;
      var haveAvail = false;
      for (final r in rows) {
        afterUsed += _num(r['used_total'] ?? r['used']) ?? 0;
        afterAvail += _num(r['available']) ?? 0;
        final snap = ch['${r['account_id'] ?? r['accountId'] ?? ''}'];
        if (snap is Map) {
          final u = _num(snap['used']);
          final a = _num(snap['available']);
          if (u != null) {
            bu += u;
            haveUsed = true;
          }
          if (a != null) {
            ba += a;
            haveAvail = true;
          }
        }
      }
      beforeUsed = haveUsed ? bu : null;
      beforeAvail = haveAvail ? ba : null;
    }

    // 先把新快照写掉：无论记不记账，下一轮都要拿它当基线
    final fresh = <String, Object?>{};
    for (final r in rows) {
      final id = '${r['account_id'] ?? r['accountId'] ?? ''}';
      if (id.isEmpty) continue;
      fresh[id] = {
        'used': _num(r['used_total'] ?? r['used']) ?? 0,
        'available': _num(r['available']) ?? 0,
        'ts': _now(),
      };
    }
    all[channel] = fresh;
    _saveSnapshots(all);

    double? used;
    if (beforeUsed != null && afterUsed >= beforeUsed - 1e-6) {
      final d = _round(afterUsed - beforeUsed);
      if (d > 0) used = d;
    }
    if (used == null &&
        beforeAvail != null &&
        afterAvail <= beforeAvail + 1e-6) {
      final d = _round(beforeAvail - afterAvail);
      if (d > 0) used = d;
    }
    if (used == null) return null;

    final entry = <String, Object?>{
      'id': _nextId(),
      'ts': _now(),
      'run_id': runId,
      'channel': channel,
      'account_id': keyAccount,
      'nickname': keyNick,
      'provider': provider,
      'model': model,
      'task': task,
      'book_id': bookId,
      'before': _round(beforeAvail ?? 0),
      'after': _round(afterAvail),
      'used': used,
    };
    _append(entry);
    return entry;
  }

  void _append(Map<String, Object?> entry) {
    final f = File(ledgerPath)..parent.createSync(recursive: true);
    final raf = f.openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(utf8.encode('${jsonEncode(entry)}\n'));
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  int _nextId() => entries().length + 1;

  // ---------------------------------------------------------------- 查询

  List<Map<String, Object?>> entries() {
    final f = File(ledgerPath);
    if (!f.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final line in const LineSplitter().convert(f.readAsStringSync())) {
      if (line.trim().isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is Map) out.add(v.map((k, x) => MapEntry('$k', x)));
      } on FormatException {
        continue;                              // 半行（断电）跳过
      }
    }
    return out;
  }

  /// 账单页。`includePool` 会把「渠道汇总」那几条也带上 ——
  /// 走网关时宿主内部选号，扣的分记在 `*` 上，只按账号过滤会永远看到空账单。
  Map<String, Object?> page({
    String channel = '',
    String accountId = '',
    int limit = 20,
    bool includePool = true,
  }) {
    final all = entries();
    final filtered = [
      for (final e in all)
        if ((channel.isEmpty || e['channel'] == channel) &&
            (accountId.isEmpty ||
                e['account_id'] == accountId ||
                (includePool && e['account_id'] == '*')))
          e,
    ];
    final total = filtered.fold<double>(
        0, (n, e) => n + ((e['used'] as num?)?.toDouble() ?? 0));
    final tail = filtered.length <= limit
        ? filtered
        : filtered.sublist(filtered.length - limit);
    return {
      'ok': true,
      'count': filtered.length,
      'total_used': _round(total),
      'entries': tail.reversed.toList(),
    };
  }

  /// 某一轮调用花了多少（界面底部那行「积分 −12」用的）。
  Map<String, Object?>? forRun(int runId) {
    for (final e in entries()) {
      if (e['run_id'] == runId) return e;
    }
    return null;
  }

  static double? _num(Object? v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    return double.tryParse('$v');
  }

  static double _round(double v) => double.parse(v.toStringAsFixed(4));

  static double _now() => DateTime.now().millisecondsSinceEpoch / 1000.0;
}
