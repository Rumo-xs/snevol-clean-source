/// JetHub 面板的纯 Dart 实现：直接说宿主的 RPC 协议，不再经 Python。
///
/// 宿主（node 进程）仍是个外部程序 —— 那是 JetHub 自己的实现，不属于本软件；
/// 我们这边**一行 Python 都不需要**。
///
/// 协议（与 `engine/snevol/llm/jethub_rpc.py` 完全一致）：
///   POST http://127.0.0.1:8471/api/jet-hub
///   {"type":"client-request","rpcId":...,"method":"jet-hub",
///    "payload":{"method":"provider.getOrder","payload":{}}}
///   → {"result":{"ok":true,"value":...}}
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'credits.dart';

class JethubError implements Exception {
  JethubError(this.message, {this.code = 'rpc'});

  final String message;
  final String code;

  bool get offline => code == 'offline';

  @override
  String toString() => 'JetHub[$code] $message';
}

/// 渠道显示名与「能不能浏览器登录」。
///
/// 这两张表是从宿主 bundle 的条件链里读出来的，不是猜的：
/// `account.create` 只实现了 buddy/workbuddy/codearts/lobsterai/qoder(qodercn)/
/// trae/cline/loomy/raccoon/minimax/zcode/gemini，其余一律 `unknown provider`。
const Map<String, String> channelLabels = {
  'buddy': 'CodeBuddy',
  'workbuddy': 'WorkBuddy',
  'codearts': 'CodeArts',
  'lobsterai': 'LobsterAI',
  'qoder': 'Qoder',
  'qodercn': 'Qoder 国内',
  'trae': 'Trae',
  'cline': 'Cline',
  'loomy': 'Loomy',
  'raccoon': 'Raccoon',
  'minimax': 'MiniMax',
  'zcode': 'ZCode',
  'gemini': 'Gemini',
  'opencode': 'OpenCode',
  'aggregate': '聚合通道',
};

const Set<String> loginSupported = {
  'buddy', 'workbuddy', 'codearts', 'lobsterai', 'qoder', 'qodercn',
  'trae', 'cline', 'loomy', 'raccoon', 'minimax', 'zcode', 'gemini',
};

const Set<String> excludedChannels = {'workbuddy'};

class JethubClient {
  JethubClient({
    this.host = '127.0.0.1',
    this.port = 8471,
    this.timeout = const Duration(seconds: 25),
  });

  final String host;
  final int port;
  final Duration timeout;
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 3);

  Uri get endpoint => Uri.parse('http://$host:$port/api/jet-hub');

  /// 发一次 RPC，返回 `result.value`。
  Future<Object?> call(String method, [Map<String, Object?> payload = const {}]) async {
    final body = jsonEncode({
      'type': 'client-request',
      'rpcId': 'dart-${DateTime.now().microsecondsSinceEpoch}',
      'method': 'jet-hub',
      'payload': {'method': method, 'payload': payload},
    });
    Object? doc;
    try {
      final req = await _http.postUrl(endpoint);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(body));
      final resp = await req.close().timeout(timeout);
      final text = await utf8.decoder.bind(resp).join();
      doc = jsonDecode(text);
    } on SocketException catch (e) {
      throw JethubError('JetHub 宿主未启动（$host:$port）：${e.message}', code: 'offline');
    } on TimeoutException {
      throw JethubError('JetHub 宿主 ${timeout.inSeconds}s 没回音', code: 'offline');
    } on FormatException {
      throw JethubError('宿主返回的不是 JSON', code: 'protocol');
    }

    final result = doc is Map ? doc['result'] : null;
    if (result is! Map) throw JethubError('响应缺少 result', code: 'protocol');
    if (result['ok'] != true) {
      final err = result['error'];
      final msg = err is Map ? '${err['message'] ?? err['code'] ?? '未知错误'}' : '未知错误';
      throw JethubError(msg, code: err is Map ? '${err['code'] ?? 'rpc'}' : 'rpc');
    }
    return result['value'];
  }

  void close() => _http.close(force: true);
}

/// 面板业务：把宿主的原始 RPC 拼成界面要的形状。
class JethubService {
  JethubService(this.client);

  final JethubClient client;

  /// 一次把 渠道顺序 / 状态 / 网关 / 备份 / 签到 拿到手。
  /// 与 Python 版同样的顺序要求：status 需要 providers 列表。
  Future<({List<String> order, Map<String, Object?> statuses,
      Map<String, Object?> gateway, Map<String, Object?> backup,
      Map<String, Object?> auto})> core() async {
    final orderRaw = await client.call('provider.getOrder');
    final order = <String>[
      for (final x in (orderRaw is Map ? orderRaw['order'] : null) as List? ?? const [])
        '$x',
    ];
    final results = await Future.wait([
      client.call('provider.status', {'providers': order}),
      client.call('gateway.getEnabled'),
      client.call('backup.status'),
      client.call('usage.autoCheckin'),
    ]);
    Map<String, Object?> asMap(Object? v) =>
        v is Map ? v.map((k, x) => MapEntry('$k', x)) : <String, Object?>{};
    return (
      order: order,
      statuses: asMap((results[0] as Map?)?['statuses']),
      gateway: asMap(results[1]),
      backup: asMap(results[2]),
      auto: asMap(results[3]),
    );
  }

  Future<Map<String, Object?>> summary() async => _summaryOf(await core());

  Map<String, Object?> _summaryOf(
      ({List<String> order, Map<String, Object?> statuses,
        Map<String, Object?> gateway, Map<String, Object?> backup,
        Map<String, Object?> auto}) c) {
    var models = 0;
    var accounts = 0;
    for (final st in c.statuses.values) {
      final m = st is Map ? st['models'] : null;
      final a = st is Map ? st['accounts'] : null;
      models += (m is Map ? (m['total'] as num?)?.toInt() ?? 0 : 0);
      accounts += (a is Map ? (a['total'] as num?)?.toInt() ?? 0 : 0);
    }
    final addr = (c.gateway['address'] as Map?) ?? const {};
    final enabled = c.gateway['enabled'] == true;
    return {
      'ok': true,
      'host': {'root': '', 'ready': true, 'rpc_port': client.port},
      'gateway': {
        'enabled': enabled,
        'running': c.gateway['running'] == true,
        'host': '${addr['host'] ?? '127.0.0.1'}',
        'port': (addr['port'] as num?)?.toInt() ?? 8472,
        'key_masked': _maskKey('${((c.gateway['apiKey'] as Map?) ?? const {})['value'] ?? ''}'),
      },
      'catalog': {'models': models, 'declared': models, 'channels': c.statuses.length},
      'accounts': {
        'total': accounts,
        'backup': (c.backup['accounts'] as num?)?.toInt() ?? 0,
      },
      'auto_checkin': c.auto,
    };
  }

  Future<Map<String, Object?>> channels({bool credits = false}) async {
    final c = await core();
    final rows = <Map<String, Object?>>[
      for (final pid in c.order)
        if (c.statuses.containsKey(pid)) _channelRow(pid, c.statuses[pid] as Map),
    ];
    return {
      'ok': true,
      'channels': rows,
      'models': rows.fold<int>(0, (n, r) => n + (r['models'] as int)),
      'accounts': rows.fold<int>(0, (n, r) => n + (r['accounts'] as int)),
    };
  }

  Map<String, Object?> _channelRow(String pid, Map? st) {
    final models = (st?['models'] as Map?) ?? const {};
    final accounts = (st?['accounts'] as Map?) ?? const {};
    return {
      'id': pid,
      'label': channelLabels[pid] ?? pid,
      'accounts': (accounts['total'] as num?)?.toInt() ?? 0,
      'enabled_accounts': (accounts['enabled'] as num?)?.toInt() ?? 0,
      'models': (models['total'] as num?)?.toInt() ?? 0,
      'disabled_models': (models['disabled'] as num?)?.toInt() ?? 0,
      'closed': st?['closed'] == true,
      'excluded': excludedChannels.contains(pid),
      'login_supported': loginSupported.contains(pid),
    };
  }

  Future<Map<String, Object?>> accounts(String channel,
      {bool credits = false,
      void Function(List<Map<String, Object?>> rows)? onBalances}) async {
    final list = await client.call('account.list', {'provider': channel});
    final raw = (list is Map ? list['accounts'] : null) as List? ?? const [];
    Map<String, Map> balances = const {};
    if (credits) {
      final bal = await client.call('credits.balances', {'provider': channel});
      final arr = (bal is Map ? bal['accounts'] : null) as List? ?? const [];
      balances = {
        for (final a in arr)
          if (a is Map) '${a['accountId'] ?? ''}': a,
      };
    }
    if (credits && onBalances != null) {
      onBalances([
        for (final a in balances.values) balanceRow(a),
      ]);
    }
    return {
      'ok': true,
      'channel': channel,
      'queried': credits,
      'stale_after': 60,
      'accounts': [
        for (final a in raw)
          if (a is Map) _accountRow('${a['id'] ?? ''}', a, balances),
      ],
    };
  }

  Map<String, Object?> _accountRow(String id, Map a, Map<String, Map> balances) {
    final credit = balances[id];
    final balance = (credit?['balance'] as Map?) ?? const {};
    final pkgs = (balance['packages'] as List?) ?? const [];
    double sumRemaining = 0;
    double sumUsed = 0;
    for (final p in pkgs) {
      if (p is! Map) continue;
      sumRemaining += (p['remaining'] as num?)?.toDouble() ?? 0;
      sumUsed += (p['used'] as num?)?.toDouble() ?? 0;
    }
    final known = credit != null;
    final total = (balance['total'] as num?)?.toDouble();
    return {
      'id': id,
      'nickname': '${a['nickname'] ?? id}',
      'enabled': a['enabled'] == true,
      'refreshable': a['refreshable'] == true,
      'expires_at': (a['expiresAt'] as num?)?.toInt() ?? 0,
      'credits': known ? (total ?? sumRemaining) : null,
      'available': known ? sumRemaining : null,
      'package_count': known ? (balance['packages'] as List?)?.length ?? 0 : 0,
      'active_count': known
          ? [
              for (final p in pkgs)
                if (p is Map && p['active'] == true) p
            ].length
          : 0,
      'packages': known
          ? [
              for (final p in pkgs.take(8))
                if (p is Map)
                  {
                    'name': '${p['name'] ?? ''}',
                    'remaining': (p['remaining'] as num?)?.toDouble() ?? 0,
                    'total': (p['total'] as num?)?.toDouble() ?? 0,
                    'used': (p['used'] as num?)?.toDouble() ?? 0,
                    'active': p['active'] == true,
                    'cycle_end': '${p['cycleEndTime'] ?? ''}',
                    'expired': p['expiredTime'] != null,
                  },
            ]
          : <Object>[],
      'credits_source': known ? 'live' : '',
      'credits_age': known ? 0.0 : null,
      // 兼容旧字段：有的地方还读 used_total
      'used_total': known ? sumUsed : null,
    };
  }

  Future<Map<String, Object?>> overview() async {
    final c = await core();
    final rows = <Map<String, Object?>>[
      for (final pid in c.order)
        if (c.statuses.containsKey(pid)) _channelRow(pid, c.statuses[pid] as Map),
    ];
    return {
      'ok': true,
      'summary': _summaryOf(c),
      'channels': rows,
      'models': rows.fold<int>(0, (n, r) => n + (r['models'] as int)),
      'accounts': rows.fold<int>(0, (n, r) => n + (r['accounts'] as int)),
    };
  }

  /// 签到。`grow=true` 会连"成长中心任务"一起做（宿主注明单账号 90–270s）。
  Future<Map<String, Object?>> checkin({
    String channel = '',
    bool grow = false,
    List<String>? channelsIfAll,
  }) async {
    final targets = channel.isNotEmpty ? [channel] : (channelsIfAll ?? const <String>[]);
    final results = <Map<String, Object?>>[];
    var claimed = 0;
    for (final pid in targets) {
      final t0 = DateTime.now();
      try {
        final v = await client.call('credits.claimAll', {
          'provider': pid,
          'runTasks': grow,
          if (grow) 'budgetMs': 240000,
        });
        final sum = (v is Map ? v['summary'] : null) as Map? ?? const {};
        final n = (sum['claimed'] as num?)?.toInt() ?? 0;
        claimed += n;
        results.add({
          'channel': pid,
          'label': channelLabels[pid] ?? pid,
          'ok': true,
          'claimed': n,
          'summary': sum,
          'elapsed_ms': DateTime.now().difference(t0).inMilliseconds,
        });
      } on JethubError catch (e) {
        final unsupported = e.message.contains('unsupported provider');
        results.add({
          'channel': pid,
          'label': channelLabels[pid] ?? pid,
          'ok': true,
          'skipped': unsupported,
          'claimed': 0,
          'message': unsupported ? '该渠道不支持签到' : e.message,
          'elapsed_ms': DateTime.now().difference(t0).inMilliseconds,
        });
      }
    }
    return {'ok': true, 'claimed': claimed, 'results': results};
  }

  Future<Map<String, Object?>> accountCreate(String channel) async {
    if (!loginSupported.contains(channel)) {
      throw JethubError('「${channelLabels[channel] ?? channel}」不支持浏览器登录：'
          '它用的是静态 API Key', code: 'unsupported');
    }
    final v = await client.call('account.create', {'provider': channel});
    return {
      'ok': true,
      'account_id': '${(v is Map ? v['accountId'] : '') ?? ''}',
      'login_url': '${(v is Map ? v['loginUrl'] : '') ?? ''}',
    };
  }

  Future<Map<String, Object?>> loginPoll(String channel, String accountId) async {
    final v = await client.call('login.poll',
        {'accountId': accountId, 'provider': channel});
    final map = v is Map ? v.map((k, x) => MapEntry('$k', x)) : <String, Object?>{};
    // 必须包一层 `poll`：Python 引擎返回的是 `{"ok": true, "poll": {...}}`，
    // 客户端读的也是 `doc["poll"]["done"]`。原来这里直接展开到顶层，
    // 于是桌面端「登录完成」永远检测不到 —— 用户看到的是「登录了但没反应」。
    return {'ok': true, 'poll': map};
  }

  Future<Map<String, Object?>> accountDelete(String channel, String accountId) async {
    await client.call('account.delete',
        {'provider': channel, 'accountId': accountId});
    return {'ok': true};
  }

  Future<Map<String, Object?>> backupExport(String targetDir) async {
    final v = await client.call('backup.export', {}, );
    final payload = v is Map ? v['payload'] : null;
    if (payload == null) return {'ok': true, 'path': ''};
    final dir = Directory(targetDir)..createSync(recursive: true);
    final file = File('${dir.path}/jethub-backup-${DateTime.now().millisecondsSinceEpoch}.json');
    file.writeAsStringSync(
        payload is String ? payload : jsonEncode(payload), flush: true);
    return {'ok': true, 'path': file.path, 'bytes': file.lengthSync()};
  }

  static String _maskKey(String key) {
    final k = key.trim();
    if (k.isEmpty) return '';
    if (k.length <= 10) return '已配置';
    return '${k.substring(0, 4)}…${k.substring(k.length - 4)}';
  }
}
