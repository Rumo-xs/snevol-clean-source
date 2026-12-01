import 'agent_debug.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart' show LocalEngine, LocalError;

/// JetHub 分区的数据层：全部走本机引擎的 `/v1/jethub/*`，不直连宿主。
///
/// 为什么不让 Flutter 直接打宿主的 `POST /api/jet-hub` —— 那需要网关密钥与
/// RPC 信封，且 `gateway.getEnabled` / `backup.export` 会吐明文令牌。
/// 引擎已经把这两样遮成掩码与落盘路径，界面只拿得到安全的那一半。
///
/// 网络实现照抄 EngineClient 的结论：dart:io + 强制 DIRECT，
/// 不用 package:http（本机带 http_proxy 环境变量时它会污染请求行）。
class JethubChannel {
  const JethubChannel({
    required this.id,
    required this.label,
    required this.accounts,
    required this.enabledAccounts,
    required this.models,
    required this.closed,
    required this.excluded,
    required this.loginSupported,
  });

  final String id;
  final String label;
  final int accounts;
  final int enabledAccounts;
  final int models;
  final bool closed;

  /// 目录里被排除的渠道（例如 workbuddy 国际版实测 400）：界面照实显示，不藏。
  final bool excluded;

  /// 宿主是否支持这个渠道的浏览器登录。opencode / aggregate 用静态 API Key，
  /// 点「新建账号」只会拿到 `400 unknown provider` —— 干脆不给这个入口。
  final bool loginSupported;

  factory JethubChannel.fromJson(Map<String, dynamic> j) => JethubChannel(
        id: '${j['id'] ?? ''}',
        label: '${j['label'] ?? j['id'] ?? ''}',
        accounts: (j['accounts'] as num?)?.toInt() ?? 0,
        enabledAccounts: (j['enabled_accounts'] as num?)?.toInt() ?? 0,
        models: (j['models'] as num?)?.toInt() ?? 0,
        closed: j['closed'] == true,
        excluded: j['excluded'] == true,
        // 老引擎没有这个字段：缺省按「支持」处理，免得升级顺序错位时按钮突然消失
        loginSupported: j['login_supported'] != false,
      );
}

class JethubPackage {
  const JethubPackage({
    required this.name,
    required this.remaining,
    required this.total,
    required this.used,
    required this.active,
    required this.expired,
    required this.cycleEnd,
  });

  final String name;
  final double remaining;
  final double total;
  final double used;
  final bool active;
  final bool expired;
  final String cycleEnd;

  factory JethubPackage.fromJson(Map<String, dynamic> j) => JethubPackage(
        name: '${j['name'] ?? ''}',
        remaining: (j['remaining'] as num?)?.toDouble() ?? 0,
        total: (j['total'] as num?)?.toDouble() ?? 0,
        used: (j['used'] as num?)?.toDouble() ?? 0,
        active: j['active'] == true,
        expired: j['expired'] == true,
        cycleEnd: '${j['cycle_end'] ?? ''}',
      );
}

class JethubAccount {
  const JethubAccount({
    required this.id,
    required this.nickname,
    required this.enabled,
    required this.refreshable,
    required this.expiresAt,
    required this.credits,
    required this.available,
    required this.packageCount,
    required this.activeCount,
    required this.packages,
    this.creditsSource = '',
    this.creditsAge,
  });

  final String id;
  final String nickname;
  final bool enabled;
  final bool refreshable;

  /// 毫秒时间戳；0 表示没有到期时间（部分渠道是长期凭证）。
  final int expiresAt;

  /// 累计额度。**null 表示没查过**（不是 0）——界面上必须画成「—」。
  final double? credits;

  /// 真正还能用的：所有订阅包 remaining 之和。null 同上是"未查询"。
  final double? available;

  /// 订阅包总数 / 仍在周期内的包数。
  final int packageCount;
  final int activeCount;
  final List<JethubPackage> packages;

  /// `live` = 这次真打了上游；`snapshot` = 上次落库的数字；空 = 从来没查过。
  final String creditsSource;

  /// 快照距今秒数（只有 snapshot 时有值）。
  final double? creditsAge;

  bool get creditsKnown => credits != null;

  bool get fromSnapshot => creditsSource == 'snapshot';

  /// 是否值得在后台静默刷新一次。
  ///
  /// 判据：没数字 → 必须查；数字来自快照且超过 60 秒 → 查；实时数字 → 不查
  /// （刚查完再查一遍纯属浪费上游调用，还会让界面闪数字）。
  bool needsRefresh({double staleAfter = 60}) {
    if (!creditsKnown) return true;
    if (!fromSnapshot) return false;
    return (creditsAge ?? staleAfter + 1) >= staleAfter;
  }

  /// 「3 分钟前」这种标注。null 表示实时值，不标注。
  String? get ageLabel {
    if (!fromSnapshot) return null;
    final s = creditsAge ?? 0;
    if (s < 60) return '${s.round()} 秒前';
    if (s < 3600) return '${(s / 60).floor()} 分钟前';
    if (s < 86400) return '${(s / 3600).floor()} 小时前';
    return '${(s / 86400).floor()} 天前';
  }

  /// 积分文案：整数不带小数点，非整数保留一位（上游有 3052.22 这种值）。
  static String fmt(double? v) {
    if (v == null) return '—';
    if ((v - v.roundToDouble()).abs() < 0.005) return '${v.round()}';
    return v.toStringAsFixed(1);
  }

  DateTime? get expiry =>
      expiresAt <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(expiresAt);

  factory JethubAccount.fromJson(Map<String, dynamic> j) => JethubAccount(
        id: '${j['id'] ?? ''}',
        nickname: '${j['nickname'] ?? j['id'] ?? ''}',
        enabled: j['enabled'] == true,
        refreshable: j['refreshable'] == true,
        expiresAt: (j['expires_at'] as num?)?.toInt() ?? 0,
        credits: (j['credits'] as num?)?.toDouble(),
        available: (j['available'] as num?)?.toDouble(),
        packageCount: (j['package_count'] as num?)?.toInt() ?? 0,
        activeCount: (j['active_count'] as num?)?.toInt() ?? 0,
        packages: [
          for (final p in (j['packages'] as List?) ?? const [])
            JethubPackage.fromJson(p as Map<String, dynamic>),
        ],
        creditsSource: '${j['credits_source'] ?? ''}',
        creditsAge: (j['credits_age'] as num?)?.toDouble(),
      );
}

class JethubLedgerEntry {
  const JethubLedgerEntry({
    required this.ts,
    required this.task,
    required this.model,
    required this.provider,
    required this.used,
    required this.before,
    required this.after,
    this.accountId = '',
  });

  final double ts;
  final String task;
  final String model;
  final String provider;
  final double used;
  final double before;
  final double after;

  /// `*` = 走网关时宿主内部选号，只能记在渠道汇总上（分不到具体账号）。
  final String accountId;

  bool get isPool => accountId == '*';

  factory JethubLedgerEntry.fromJson(Map<String, dynamic> j) => JethubLedgerEntry(
        ts: (j['ts'] as num?)?.toDouble() ?? 0,
        task: '${j['task'] ?? ''}',
        model: '${j['model'] ?? ''}',
        provider: '${j['provider'] ?? ''}',
        used: (j['used'] as num?)?.toDouble() ?? 0,
        before: (j['before_amt'] as num?)?.toDouble() ?? 0,
        after: (j['after_amt'] as num?)?.toDouble() ?? 0,
        accountId: '${j['account_id'] ?? ''}',
      );
}

class JethubLedgerPage {
  const JethubLedgerPage({
    required this.entries,
    required this.totalUsed,
    required this.count,
  });

  final List<JethubLedgerEntry> entries;
  final double totalUsed;
  final int count;

  factory JethubLedgerPage.fromJson(Map<String, dynamic> j) => JethubLedgerPage(
        entries: [
          for (final e in (j['entries'] as List?) ?? const [])
            JethubLedgerEntry.fromJson(e as Map<String, dynamic>),
        ],
        totalUsed: (j['total_used'] as num?)?.toDouble() ?? 0,
        count: (j['count'] as num?)?.toInt() ?? 0,
      );
}

class JethubSummary {
  const JethubSummary({
    required this.hostRoot,
    required this.ready,
    required this.gatewayRunning,
    required this.gatewayAddress,
    required this.keyMasked,
    required this.models,
    required this.channels,
    required this.accounts,
    required this.autoCheckinLine,
  });

  final String hostRoot;
  final bool ready;
  final bool gatewayRunning;
  final String gatewayAddress;
  final String keyMasked;
  final int models;
  final int channels;
  final int accounts;

  /// 自动签到的一句话结论，宿主没给过就是空串。
  final String autoCheckinLine;

  factory JethubSummary.fromJson(Map<String, dynamic> j) {
    final host = (j['host'] as Map?)?.cast<String, dynamic>() ?? const {};
    final gw = (j['gateway'] as Map?)?.cast<String, dynamic>() ?? const {};
    final cat = (j['catalog'] as Map?)?.cast<String, dynamic>() ?? const {};
    final acc = (j['accounts'] as Map?)?.cast<String, dynamic>() ?? const {};
    final auto = ((j['auto_checkin'] as Map?)?['autoCheckin'] as Map?)?.cast<String, dynamic>();
    return JethubSummary(
      hostRoot: '${host['root'] ?? ''}',
      ready: host['ready'] == true,
      gatewayRunning: gw['running'] == true,
      gatewayAddress: '${gw['host'] ?? '127.0.0.1'}:${gw['port'] ?? ''}',
      keyMasked: '${gw['key_masked'] ?? ''}',
      models: (cat['models'] as num?)?.toInt() ?? 0,
      channels: (cat['channels'] as num?)?.toInt() ?? 0,
      accounts: (acc['total'] as num?)?.toInt() ?? 0,
      autoCheckinLine: '${auto?['lastResult'] ?? ''}',
    );
  }
}

/// 一次签到里某个渠道的结果。
class JethubCheckinLine {
  const JethubCheckinLine({
    required this.channel,
    required this.label,
    required this.ok,
    required this.text,
    this.skipped = false,
  });

  final String channel;
  final String label;
  final bool ok;
  final String text;

  /// 「这个渠道没有签到实现」——既不是成功也不是失败，界面上别画成红的。
  final bool skipped;
}

class JethubClient {
  JethubClient({required this.baseUrl, required this.token, this.local});

  final String baseUrl;
  final String token;

  /// 进程内引擎。非空时不再走 socket —— 否则 `Uri.parse('http://local/...')`
  /// 会真的去解析主机名 `local`，报 `Failed host lookup: 'local'`。
  /// JetHub 页在进程内引擎下曾经整页连不上，根因就是这里没有这个分支。
  final LocalEngine? local;
  HttpClient? _http;

  /// **复用同一个连接**。实测（2026-10-30，本机 Windows）：新建一条到
  /// 127.0.0.1 的连接再发一个请求要 ~250–300ms（延迟 ACK），同一条连接上的
  /// 第二个请求只要 1–3ms。以前每个请求都 new 一个 HttpClient 再 force close，
  /// 一屏三次请求就白等将近一秒 —— 这才是「JetHub 加载慢」的主因。
  HttpClient _client() => _http ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    // 刷积分/签到要串好几个上游，单请求可能几十秒，别用默认空转超时掐掉。
    ..idleTimeout = const Duration(minutes: 5)
    ..findProxy = ((_) => 'DIRECT');

  Uri _uri(String path, [Map<String, String>? query]) =>
      Uri.parse('$baseUrl$path').replace(queryParameters: query);

  Future<Map<String, dynamic>> _json(String method, Uri uri,
      {Object? body, Duration timeout = const Duration(seconds: 90)}) async {
    final engine = local;
    if (engine != null) {
      try {
        final res = await engine.call(
            method, '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}',
            body: body);
        if (res is Map) return res.map((k, v) => MapEntry('$k', v));
        return {'data': res};
      } on LocalError catch (e) {
        throw Exception(e.message);
      }
    }
    final client = _client();
    try {
      final req = await client.openUrl(method, uri);
      req.headers.set('x-snevol-token', token);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final resp = await req.close().timeout(timeout);
      final text = await utf8.decoder.bind(resp).join();
      if (resp.statusCode >= 400) {
        throw Exception(_brief(text, resp.statusCode));
      }
      if (text.isEmpty) return <String, dynamic>{};
      return jsonDecode(text) as Map<String, dynamic>;
    } catch (e) {
      // 宿主要么没起、要么回了非 JSON（比如 HTML 错误页）——
      // 静默返回空 Map 会让上层以为"成功但没数据"，排查时毫无线索
      agentTrace('warn', '宿主返回非 JSON：$e');
      // 连接可能已经失效（宿主重启过）。丢掉这份池，下次重建一条，
      // 而不是像以前那样每个请求结束就 force close。
      _http = null;
      rethrow;
    }
  }

  String _brief(String text, int status) {
    // 引擎的 4xx/5xx 是 {"detail": "..."}，取 detail 比丢原文更好排查。
    try {
      final doc = jsonDecode(text);
      if (doc is Map && doc['detail'] != null) return 'HTTP $status · ${doc['detail']}';
    } catch (_) {
      // 落到原文截断
    }
    final t = text.replaceAll('\n', ' ');
    return 'HTTP $status · ${t.length <= 120 ? t : '${t.substring(0, 120)}…'}';
  }

  /// 积分账单：某账号（accountId 为空则整渠道）的消耗记录。
  Future<JethubLedgerPage> ledger({String channel = '', String accountId = '', int limit = 20}) async {
    final doc = await _json('GET', _uri('/v1/credits/ledger', {
      if (channel.isNotEmpty) 'channel': channel,
      if (accountId.isNotEmpty) 'account_id': accountId,
      'limit': '$limit',
    }));
    return JethubLedgerPage.fromJson(doc);
  }

  /// 某一轮调用的积分消耗。结算是后台异步的，`pending` 为 true 表示还没算完。
  Future<({bool pending, double used})> runCredits(int runId) async {
    final doc = await _json('GET', _uri('/v1/credits/run/$runId'));
    return (
      pending: doc['pending'] == true,
      used: (doc['used'] as num?)?.toDouble() ?? 0,
    );
  }

  Future<JethubSummary> summary() async =>
      JethubSummary.fromJson(await _json('GET', _uri('/v1/jethub/summary')));

  /// 一次拿汇总 + 渠道表。
  ///
  /// 以前是 summary() 和 channels() 两次串行请求；在 Windows 上每次新建连接
  /// 要多付 ~250ms（延迟 ACK），两次就是半秒起。合成一个接口后只付一次。
  Future<({JethubSummary summary, List<JethubChannel> channels})> overview() async {
    final doc = await _json('GET', _uri('/v1/jethub/overview'));
    final summary = JethubSummary.fromJson(
        (doc['summary'] as Map?)?.cast<String, dynamic>() ?? const {});
    final channels = [
      for (final c in (doc['channels'] as List?) ?? const [])
        JethubChannel.fromJson(c as Map<String, dynamic>),
    ];
    return (summary: summary, channels: channels);
  }

  Future<List<JethubChannel>> channels() async {
    final doc = await _json('GET', _uri('/v1/jethub/channels'));
    return [
      for (final c in (doc['channels'] as List?) ?? const [])
        JethubChannel.fromJson(c as Map<String, dynamic>),
    ];
  }

  /// 账号列表。`withCredits=false`（默认）不查积分 —— 那一步要打上游，
  /// 可能十几秒；只有点「刷新积分」时才拉。
  Future<List<JethubAccount>> accounts(String channel, {bool withCredits = false}) async {
    final doc = await _json(
      'GET',
      _uri('/v1/jethub/accounts', {'channel': channel, 'credits': withCredits ? '1' : '0'}),
      timeout: withCredits ? const Duration(seconds: 120) : const Duration(seconds: 30),
    );
    return [
      for (final a in (doc['accounts'] as List?) ?? const [])
        JethubAccount.fromJson(a as Map<String, dynamic>),
    ];
  }

  /// 签到：发一个后台任务，再轮询到结束。
  ///
  /// 以前这里是一个同步 POST —— 宿主做成长任务时单账号要 90–270 秒，
  /// 前端 90 秒超时先到，用户看到「宿主未响应」，其实积分后来到账了。
  /// 现在 `grow=false` 只做日常签到（1–3 秒），要成长积分得显式要。
  Future<({int claimed, List<JethubCheckinLine> lines, int elapsedMs})> checkin(
      String channel, {bool grow = false}) async {
    final started = DateTime.now();
    final doc = await _json(
      'POST',
      _uri('/v1/jethub/checkin'),
      body: {'channel': channel, 'grow': grow},
      timeout: const Duration(seconds: 30),
    );
    final jobId = '${doc['job_id'] ?? ''}';
    if (jobId.isEmpty) {
      return (claimed: 0, lines: <JethubCheckinLine>[], elapsedMs: 0);
    }

    final limit = grow ? const Duration(minutes: 12) : const Duration(minutes: 2);
    while (DateTime.now().difference(started) < limit) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      final st = await _json('GET', _uri('/v1/jethub/checkin/$jobId'),
          timeout: const Duration(seconds: 20));
      if ('${st['state']}' == 'running') continue;
      final lines = <JethubCheckinLine>[];
      for (final r in (st['results'] as List?) ?? const []) {
        final m = (r as Map?)?.cast<String, dynamic>() ?? const {};
        final summary = (m['summary'] as Map?)?.cast<String, dynamic>() ?? const {};
        lines.add(JethubCheckinLine(
          channel: '${m['channel'] ?? ''}',
          label: '${m['label'] ?? m['channel'] ?? ''}',
          ok: m['ok'] == true,
          skipped: m['skipped'] == true,
          text: m['ok'] == true
              ? (m['skipped'] == true ? '${m['message'] ?? '不支持'}' : _claimText(summary))
              : '${m['message'] ?? '失败'}',
        ));
      }
      final err = '${st['error'] ?? ''}';
      if (err.isNotEmpty && lines.isEmpty) throw Exception(err);
      return (
        claimed: (st['claimed'] as num?)?.toInt() ?? 0,
        lines: lines,
        elapsedMs: (st['elapsed_ms'] as num?)?.toInt() ?? 0,
      );
    }
    throw Exception(
        '签到任务还没结束（${grow ? '成长任务单账号可达几分钟' : '上游没回音'}）；过一会儿刷新积分看看');
  }

  static String _claimText(Map<String, dynamic> s) {
    final claimed = (s['claimed'] as num?)?.toInt() ?? 0;
    final already = (s['alreadyClaimed'] as num?)?.toInt() ?? 0;
    final failed = (s['failed'] as num?)?.toInt() ?? 0;
    final parts = <String>[];
    if (claimed > 0) parts.add('领取 $claimed 个');
    if (already > 0) parts.add('今天已领 $already 个');
    if (failed > 0) parts.add('失败 $failed 个');
    return parts.isEmpty ? '无可领取' : parts.join(' · ');
  }

  /// 开登录会话：拿 URL 让前端外跳系统浏览器，再轮询 poll 等回填。
  Future<({String accountId, String url})> createAccount(String channel) async {
    final doc = await _json('POST', _uri('/v1/jethub/account/create'),
        body: {'channel': channel}, timeout: const Duration(seconds: 60));
    return (accountId: '${doc['account_id'] ?? ''}', url: '${doc['login_url'] ?? ''}');
  }

  Future<bool> pollLogin(String channel, String accountId) async {
    final doc = await _json('POST', _uri('/v1/jethub/login/poll'),
        body: {'channel': channel, 'account_id': accountId});
    final poll = (doc['poll'] as Map?)?.cast<String, dynamic>() ?? const {};
    return poll['done'] == true;
  }

  /// 删账号。登录没走完时用它清掉宿主里那条空壳记录。
  Future<void> deleteAccount(String channel, String accountId) async {
    await _json('POST', _uri('/v1/jethub/account/delete'),
        body: {'channel': channel, 'account_id': accountId});
  }

  Future<String> exportBackup() async {
    final doc = await _json('POST', _uri('/v1/jethub/backup/export'),
        timeout: const Duration(seconds: 90));
    return '${doc['path'] ?? ''}';
  }
}
