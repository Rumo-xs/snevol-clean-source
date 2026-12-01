/// JetHub 的**纯 Dart 实现**：不再需要 node 宿主。
///
/// 原来手机上这条路是断的：jethub 宿主是 node 程序（8471/8472），Android 没有 node，
/// 于是 `buddy/*` 那 138 个模型在手机上全部不可用。但宿主本身很薄 ——
/// 它做的事就是「拿本地账号的 access_token，转发到 copilot.tencent.com」。
/// 这层用 Dart 直接实现，手机就不需要任何外部进程。
///
/// 覆盖范围（v1）：
///   GET  /v1/models            → 读 providers/jethub.json 的模型表
///   POST /v1/chat/completions  → 转发到上游，SSE 原样透传
///   账号：读 `<home>/jethub/credentials.yaml`（与 node 宿主同一份文件格式）
///   续期：expires_at 快到期时用 refresh_token 换一次
///
/// 还没做：签到 / 积分 / 13 个渠道的差异化登录（那些仍走桌面端的 node 宿主）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'paths.dart';

class JethubDart {
  JethubDart({
    required this.port,
    String? credentialsPath,
    String? providersPath,
  })  : credentialsFile = File(credentialsPath ??
            joinPath([Paths.home, 'jethub', 'credentials.yaml'])),
        providersFile = File(providersPath ??
            joinPath([Paths.userProviderDirs.first, 'jethub.json']));

  final int port;
  final File credentialsFile;
  final File providersFile;

  static const _chatBase = 'https://copilot.tencent.com/v2';
  static const _refreshPath = '/v2/plugin/auth/token/refresh';
  static const _ua = 'WorkBuddy/1.0 (dart-gateway)';

  late final File _logFile =
      File(joinPath([Paths.home, 'jethub', 'gateway.log']));

  void _log(String msg) {
    try {
      _logFile.parent.createSync(recursive: true);
      _logFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()} $msg\n',
        mode: FileMode.append,
        flush: true,
      );
    } on Object {
      // 日志写不进去不该影响转发
    }
  }

  HttpServer? _server;
  _BuddyAccount? _account;
  DateTime _loadedAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastError = '';

  /// 让外部（设置页保存凭据后）能立刻生效。
  void invalidate() {
    _account = null;
    _loadedAt = DateTime.fromMillisecondsSinceEpoch(0);
  }

  String get lastError => _lastError;
  bool get hasAccount => _account != null;

  Future<int> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _server = server;
    server.listen(_handle);
    return server.port;
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  // ---------------------------------------------------------------- 路由

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      if (req.method == 'GET' && req.uri.path == '/v1/models') {
        return _json(res, {'object': 'list', 'data': await _models()});
      }
      if (req.method == 'POST' && req.uri.path == '/v1/chat/completions') {
        return await _chat(req, res);
      }
      if (req.method == 'GET' && req.uri.path == '/health') {
        return _json(res, {
          'ok': _account != null,
          'account': _account?.nickname ?? '',
          'error': _lastError,
        });
      }
      res.statusCode = 404;
      await _json(res, {'error': {'message': 'not found', 'code': 'not_found'}});
    } catch (e) {
      _lastError = '$e';
      try {
        res.statusCode = 500;
        await _json(res, {
          'error': {'message': '$e', 'code': 'gateway_error'}
        });
      } on Object {
        // 已经关掉了
      }
    }
  }

  Future<List<Map<String, Object?>>> _models() async {
    if (!providersFile.existsSync()) return const [];
    final raw = jsonDecode(providersFile.readAsStringSync());
    if (raw is! Map) return const [];
    final models = (raw['models'] as List?) ?? const [];
    return [
      for (final m in models)
        if (m is Map)
          {
            // 声明里的 id 本身就可能带 `buddy/` 前缀，别重复加
            'id': '${m['id']}'.contains('/') ? '${m['id']}' : 'buddy/${m['id']}',
            'object': 'model',
            'owned_by': 'buddy',
            'name': m['label'] ?? m['id'],
          },
    ];
  }

  Future<void> _chat(HttpRequest req, HttpResponse res) async {
    final body = jsonDecode(await utf8.decoder.bind(req).join());
    if (body is! Map) {
      res.statusCode = 400;
      return _json(res, {'error': {'message': 'body 不是对象'}});
    }
    final acct = await _ensureAccount();
    if (acct == null) {
      res.statusCode = 401;
      return _json(res, {
        'error': {
          'message': _lastError.isEmpty
              ? '没有可用的 JetHub 账号：把桌面端的 '
                  'jethub/credentials.yaml 复制到手机的 <home>/jethub/ 下'
              : _lastError,
          'code': 'no_jethub_account',
        }
      });
    }

    _log('chat ← model=${body['model']} max_tokens=${body['max_tokens']} '
        'stream=${body['stream']} msgs=${(body['messages'] as List?)?.length}');
    final payload = Map<String, Object?>.from(body);
    // 上游不认 `buddy/` 前缀
    final model = '${payload['model'] ?? ''}';
    payload['model'] = model.startsWith('buddy/') ? model.substring(6) : model;
    payload['stream'] = true;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      final up = await client.postUrl(Uri.parse('$_chatBase/chat/completions'));
      up.headers.set('authorization', 'Bearer ${acct.accessToken}');
      up.headers.set('content-type', 'application/json');
      up.headers.set('accept', 'text/event-stream');
      up.headers.set('user-agent', _ua);
      if (acct.domain.isNotEmpty) up.headers.set('x-domain', acct.domain);
      // 必须走 utf8 字节：HttpClient.write 默认按 latin1 编码，
      // 中文正文会直接抛 "Contains invalid characters"。
      up.add(utf8.encode(jsonEncode(payload)));

      final sw = Stopwatch()..start();
      final resp = await up.close();
      _log('chat → upstream ${resp.statusCode} after ${sw.elapsedMilliseconds}ms');
      if (resp.statusCode != 200) {
        final text = await utf8.decoder.bind(resp).join();
        res.statusCode = resp.statusCode;
        res.headers.contentType = ContentType.json;
        res.write(text);
        await res.close();
        return;
      }
      res.statusCode = 200;
      res.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      res.headers.set('cache-control', 'no-cache');
      // 逐行透传：不解析、不重组，上游怎么发就怎么给
      var bytes = 0;
      var chunks = 0;
      var firstAt = -1;
      await for (final chunk in resp) {
        if (firstAt < 0) {
          firstAt = sw.elapsedMilliseconds;
          _log('chat · 首块 ${firstAt}ms ${chunk.length}B');
        }
        bytes += chunk.length;
        chunks++;
        res.add(chunk);
        await res.flush();
      }
      _log('chat ✓ 完成 ${sw.elapsedMilliseconds}ms · $chunks 块 / $bytes 字节');
      await res.close();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _json(HttpResponse res, Object? body) async {
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    await res.close();
  }

  // ---------------------------------------------------------------- 账号

  Future<_BuddyAccount?> _ensureAccount() async {
    final cached = _account;
    final fresh = DateTime.now().difference(_loadedAt).inSeconds < 2;
    if (cached != null && fresh && !cached.nearExpiry) return cached;
    final list = _parseAccounts();
    if (list.isEmpty) {
      _lastError = 'credentials.yaml 里没有 BUDDY_ACCOUNT_* 账号';
      _account = null;
      return null;
    }
    // 取最晚到期的那一个
    list.sort((a, b) => b.expiresAt.compareTo(a.expiresAt));
    var acct = list.first;
    if (acct.nearExpiry) {
      final refreshed = await _refresh(acct);
      if (refreshed != null) acct = refreshed;
    }
    _account = acct;
    _loadedAt = DateTime.now();
    _lastError = '';
    return acct;
  }

  List<_BuddyAccount> _parseAccounts() {
    if (!credentialsFile.existsSync()) return const [];
    final lines = credentialsFile.readAsLinesSync();
    final out = <_BuddyAccount>[];

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (!line.startsWith('  BUDDY_ACCOUNT')) continue;
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final key = line.substring(0, colon).trim();
      var value = line.substring(colon + 1).trim();

      // 这套文件是 `KEY: '{"json"...}'`，值跨多行（YAML 单引号标量，
      // 换行折叠成空格）。逐行读到收尾的单引号为止。
      if (value.startsWith("'")) {
        value = value.substring(1);
        final buf = StringBuffer(value);
        while (!_closedQuote(buf.toString()) && i + 1 < lines.length) {
          i++;
          buf.write(' ');
          buf.write(lines[i].trim());
        }
        value = buf.toString();
        if (value.endsWith("'")) {
          value = value.substring(0, value.length - 1);
        }
      }
      if (!value.startsWith('{')) continue;
      try {
        final j = jsonDecode(value);
        if (j is! Map) continue;
        final token = '${j['access_token'] ?? ''}';
        if (token.isEmpty) continue;
        out.add(_BuddyAccount(
          label: key,
          accessToken: token,
          refreshToken: '${j['refresh_token'] ?? ''}',
          // 上游有的版本给字符串、有的给数字：两种都收
          expiresAt: _asInt(j['expires_at']),
          domain: '${j['domain'] ?? ''}',
          nickname: '${j['nickname'] ?? ''}',
        ));
      } on FormatException {
        continue;
      }
    }
    return out;
  }

  /// 单引号标量里不会出现裸 `'`（JSON 的引号都是双引号），
  /// 所以"以 ' 结尾"就是结束。
  bool _closedQuote(String s) {
    final t = s.trimRight();
    return t.length > 1 && t.endsWith("'") && !t.endsWith("\\'");
  }

  Future<_BuddyAccount?> _refresh(_BuddyAccount acct) async {
    if (acct.refreshToken.isEmpty) {
      _lastError = 'access_token 已过期且没有 refresh_token，请重新登录';
      return null;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.postUrl(Uri.parse('$_chatBase$_refreshPath'));
      req.headers.set('authorization', 'Bearer ${acct.accessToken}');
      req.headers.set('x-refresh-token', acct.refreshToken);
      req.headers.set('user-agent', _ua);
      if (acct.domain.isNotEmpty) req.headers.set('x-domain', acct.domain);
      req.headers.contentType = ContentType.json;
      req.write('{}');
      final resp = await req.close();
      final text = await utf8.decoder.bind(resp).join();
      if (resp.statusCode != 200) {
        _lastError = '续期失败 HTTP ${resp.statusCode}：${text.substring(0, text.length > 120 ? 120 : text.length)}';
        return null;
      }
      final j = jsonDecode(text);
      if (j is! Map) return null;
      final data = (j['data'] as Map?) ?? j;
      final token = '${data['access_token'] ?? ''}';
      if (token.isEmpty) {
        _lastError = '续期响应里没有 access_token';
        return null;
      }
      return _BuddyAccount(
        label: acct.label,
        accessToken: token,
        refreshToken: '${data['refresh_token'] ?? acct.refreshToken}',
        expiresAt: _asInt(data['expires_at']) == 0
            ? DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600
            : _asInt(data['expires_at']),
        domain: acct.domain,
        nickname: acct.nickname,
      );
    } catch (e) {
      _lastError = '续期异常：$e';
      return null;
    } finally {
      client.close(force: true);
    }
  }
}

int _asInt(Object? v) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? 0;
  return 0;
}

class _BuddyAccount {
  _BuddyAccount({
    required this.label,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.domain,
    required this.nickname,
  });

  final String label;
  final String accessToken;
  final String refreshToken;
  final int expiresAt;
  final String domain;
  final String nickname;

  /// 到期时间可能是秒也可能是毫秒：两种都归一化后再比。
  bool get nearExpiry {
    if (expiresAt == 0) return false;
    final ms = expiresAt > 100000000000 ? expiresAt : expiresAt * 1000;
    return DateTime.now().millisecondsSinceEpoch > ms - 120000;
  }
}
