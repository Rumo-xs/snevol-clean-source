/// JetHub 登录（纯 Dart）。
///
/// Android / iOS 上没有 node 宿主，但**登录本身不依赖宿主** —— 它只是
/// 三个 HTTP 请求加一次浏览器往返：
///
///   1. `POST /v2/plugin/auth/state?platform=ide` → `{state, authUrl}`
///   2. 用户在自己浏览器里打开 authUrl 完成登录
///   3. `GET /v2/plugin/auth/token?state=…` 轮询，拿到 accessToken
///   4. `GET /v2/plugin/login/account?state=…` 拿昵称 / uid
///
/// 协议常量与字段映射逐条对照宿主的 `build/main.cjs`（`lib/buddy.js` 段）：
/// `fetchAuthState` / `loopGetToken` / `parseTokenData` / `buildCredential`。
/// **没有一条是猜的**。改动上游协议时只需要动这一份文件。
///
/// 只覆盖 buddy / workbuddy：其余 11 个渠道各走各的协议（OAuth 回调服务器、
/// PKCE、DPoP……），逐个复刻的成本远高于「粘一段凭据」。
library;

import 'dart:convert';
import 'dart:io';

import 'jethub_channels.dart';
import 'paths.dart';

const String _endpoint = 'https://copilot.tencent.com';
const String _apiDomain = 'copilot.tencent.com';
const String _userAgent = 'CodeBuddyIDE/1.106.1';
const String _authStatePath = '/v2/plugin/auth/state';
const String _authTokenPath = '/v2/plugin/auth/token';
const String _loginAccountPath = '/v2/plugin/login/account';

/// 上游用这个业务码表示「用户还没在浏览器里点完」。
const int _codeTokenNotReady = 11217;

/// 登录会话活 5 分钟，与宿主的 LOGIN_TIMEOUT_MS 一致。
const int _loginTtlMs = 5 * 60 * 1000;

/// 本实现支持的渠道。其余渠道仍走「粘凭据」。


class _Session {
  _Session(this.accountId, this.state, this.loginUrl)
      : at = DateTime.now(),
        adapterSession = null;
  _Session.ofAdapter(this.accountId, this.adapterSession)
      : state = '',
        loginUrl = adapterSession!.loginUrl,
        at = DateTime.now();
  final String accountId;
  final String state;
  final String loginUrl;
  final DateTime at;

  /// 非空表示走的是 [ChannelLogin] 适配器（qodercn 等），
  /// 轮询要拿它自己的 verifier/nonce。
  final ChannelLoginSession? adapterSession;
}

class JethubLogin {
  JethubLogin({String? credentialsPath})
      : credentialsFile = File(credentialsPath ??
            joinPath([Paths.home, 'jethub', 'credentials.yaml']));

  final File credentialsFile;
  final Map<String, _Session> _sessions = {};
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12);

  bool supports(String channel) => dartLoginChannels.contains(channel);

  /// 第一步：换一个 state 与登录地址。不碰凭据，纯网络。
  Future<Map<String, Object?>> start(String channel) async {
    if (!supports(channel)) {
      throw StateError('「$channel」的登录协议和 buddy 不同，这一版只做了 buddy / workbuddy；'
          '其他渠道请粘 credentials.yaml 里的 BUDDY_ACCOUNT 值');
    }
    // 有专属适配器的渠道先走适配器（qodercn 等）。
    // 它们和 buddy 不是一套协议：没有 auth/state，直接是 PKCE + 轮询。
    final adapter = channelLoginOf(channel);
    if (adapter != null) {
      final cs = await adapter.start();
      final id = '$channel-${_shortId()}';
      _sessions[id] = _Session.ofAdapter(id, cs);
      return {'ok': true, 'dart': true, 'account_id': id, 'login_url': cs.loginUrl};
    }

    final (status, body) = await _request(
        'POST', '$_endpoint$_authStatePath?platform=ide', _stateHeaders);
    if (status != 200) {
      throw StateError('auth/state HTTP $status：${_msgOf(body)}');
    }
    final data = _mapOf(body?['data']);
    final state = _str(data, 'state');
    final authUrl = _str(data, 'authUrl');
    if (state.isEmpty) throw StateError('auth/state 响应里没有 state');
    if (authUrl.isEmpty) throw StateError('auth/state 响应里没有 authUrl');

    final id = '$channel-${_shortId()}';
    _sessions[id] = _Session(id, state, authUrl);
    return {'ok': true, 'dart': true, 'account_id': id, 'login_url': authUrl};
  }

  /// 第二步：轮询。拿到 token 就落盘，前端下一次查询就能看到账号。
  ///
  /// 返回结构与 Python 引擎的 `/v1/jethub/login/poll` 对齐：`{ok, poll:{...}}`。
  Future<Map<String, Object?>> poll(String channel, String accountId) async {
    final s = _sessions[accountId];
    if (s == null) {
      return {
        'ok': true,
        'poll': {'done': false, 'note': '会话不在了，请重新点登录'}
      };
    }
    if (DateTime.now().difference(s.at).inMilliseconds > _loginTtlMs) {
      _sessions.remove(accountId);
      return {
        'ok': true,
        'poll': {'done': false, 'note': '登录超时（5 分钟），请重新点登录'}
      };
    }

    final adapterSession = s.adapterSession;
    if (adapterSession != null) {
      final adapter = channelLoginOf(channel);
      if (adapter == null) {
        _sessions.remove(accountId);
        return {
          'ok': true,
          'poll': {'done': false, 'note': '这个渠道的登录流程没登记'}
        };
      }
      try {
        final cred = await adapter.poll(adapterSession);
        if (cred == null) {
          return {'ok': true, 'poll': {'done': false, 'note': ''}};
        }
        _saveCredentialAs(adapter.credentialRef, cred);
        _sessions.remove(accountId);
        return {'ok': true, 'poll': {'done': true}};
      } catch (e) {
        return {'ok': true, 'poll': {'done': false, 'note': '$e'}};
      }
    }

    final (status, body) = await _request(
        'GET', '$_endpoint$_authTokenPath?state=${Uri.encodeComponent(s.state)}', {
      'X-No-Authorization': 'true',
      'User-Agent': _userAgent,
    });

    if (status == 200) {
      final data = body?['data'];
      if (data is Map) {
        final token = _tokenOf(data);
        if ('${token['access_token']}'.isNotEmpty) {
          final account = await _account(input: _mapOf(data), state: s.state);
          final cred = {...token, ...account};
          _saveCredential(cred);
          _sessions.remove(accountId);
          return {
            'ok': true,
            'poll': {
              'done': true,
              'success': true,
              'nickname': '${cred['nickname'] ?? ''}',
              'account_id': accountId,
            }
          };
        }
      }
      return {
        'ok': true,
        'poll': {'done': false}
      };
    }

    final code = _codeOf(body);
    if (code == _codeTokenNotReady) {
      return {
        'ok': true,
        'poll': {'done': false}
      };
    }
    throw StateError('auth/token HTTP $status code=$code：${_msgOf(body)}');
  }

  // ---- 内部 ----

  Map<String, String> get _stateHeaders => {
        'X-Domain': _apiDomain,
        'X-No-Authorization': 'true',
        'X-No-User-Id': 'true',
        'X-No-Enterprise-Id': 'true',
        'X-No-Department-Info': 'true',
        'User-Agent': _userAgent,
      };

  /// 第三步：拿昵称 / uid。失败不算致命 —— 凭据本身已经可用了。
  Future<Map<String, Object?>> _account(
      {required Map<String, Object?> input, required String state}) async {
    var nickname = _str(input, 'nickname');
    var uid = _str(input, 'uid');
    var enterpriseId = _str(input, 'enterpriseId');
    try {
      final (status, body) = await _request(
          'GET', '$_endpoint$_loginAccountPath?state=${Uri.encodeComponent(state)}', {
        'X-Domain': _str(input, 'domain').isEmpty ? _apiDomain : _str(input, 'domain'),
        'User-Agent': _userAgent,
      });
      if (status == 200) {
        final a = _mapOf(body?['data']);
        if (_str(a, 'nickname').isNotEmpty) nickname = _str(a, 'nickname');
        if (_str(a, 'uid').isNotEmpty) uid = _str(a, 'uid');
        if (_str(a, 'enterpriseId').isNotEmpty) enterpriseId = _str(a, 'enterpriseId');
      }
    } on Object {
      // 账号信息只是锦上添花
    }
    return {
      'uid': uid,
      'nickname': nickname,
      'enterprise_id': enterpriseId,
    };
  }

  /// `parseTokenData` 的等价实现（字段名逐个对齐）。
  Map<String, Object?> _tokenOf(Map data) => {
        'access_token': _str(data, 'accessToken'),
        'refresh_token': _str(data, 'refreshToken'),
        'expires_at': _expiry(data, 'expiresAt', 'expiresIn'),
        'token_type': _str(data, 'tokenType').isEmpty ? 'Bearer' : _str(data, 'tokenType'),
        'scope': _str(data, 'scope'),
        'domain': _str(data, 'domain'),
      };

  /// 绝对毫秒优先，其次相对秒。两个都没有就按 1 天后算（与宿主一致）。
  int _expiry(Map data, String absKey, String relKey) {
    final abs = _num(data[absKey]);
    if (abs != null && abs > 1e12) return abs.toInt();
    final rel = _num(data[relKey]);
    if (rel != null) {
      final base = abs != null && abs > 0 ? abs.toInt() : DateTime.now().millisecondsSinceEpoch;
      return base + rel.toInt() * 1000;
    }
    return DateTime.now().millisecondsSinceEpoch + 86400000;
  }

  /// 本地已有账号：从 `credentials.yaml` 读。
  ///
  /// 手机上**没有 node 宿主**，宿主的 `account.list` 拿不到东西；
  /// 但登录写进去的凭据就在这个文件里（格式与 node 完全一致），
  /// 所以这是手机端唯一真实可用的账号来源 —— 界面据此渲染，而不是干一句"不支持"。
  List<Map<String, Object?>> localAccounts() {
    final out = <Map<String, Object?>>[];
    try {
      if (!credentialsFile.existsSync()) return out;
      for (final line
          in const LineSplitter().convert(credentialsFile.readAsStringSync())) {
        if (!line.startsWith('  BUDDY_ACCOUNT')) continue;
        final colon = line.indexOf(':');
        if (colon <= 0) continue;
        final key = line.substring(0, colon).trim();
        var value = line.substring(colon + 1).trim();
        if (value.startsWith("'")) value = value.substring(1);
        if (value.endsWith("'")) value = value.substring(0, value.length - 1);
        if (!value.startsWith('{')) continue;
        Map<String, Object?> j;
        try {
          j = (jsonDecode(value) as Map).cast<String, Object?>();
        } catch (_) {
          continue;
        }
        final nick = '${j['nickname'] ?? j['user_name'] ?? j['name'] ?? ''}'.trim();
        out.add({
          'id': key,
          'channel': 'buddy',
          'name': nick.isEmpty ? key : nick,
          'uid': '${j['uid'] ?? j['user_id'] ?? j['account_id'] ?? ''}',
          'expires_at': j['expires_at'] ?? j['expire_at'] ?? '',
          'local': true,
        });
      }
    } catch (_) {
      // 读不出来就当没有账号，不要因为这行把整页拖崩
    }
    return out;
  }

  /// 写 `credentials.yaml`：保留已有账号，只替换同名 ref。
  ///
  /// 格式与 node 宿主完全一致（`refs:` 下一条 `KEY: '{json}'`），
  /// 所以桌面端读得懂手机登录的账号，反之亦然。
  void _saveCredential(Map<String, Object?> cred) =>
      _saveCredentialAs('BUDDY_ACCOUNT_MOBILE', cred);

  void _saveCredentialAs(String ref, Map<String, Object?> cred) {
    final kept = <String, String>{};
    if (credentialsFile.existsSync()) {
      for (final line in const LineSplitter().convert(credentialsFile.readAsStringSync())) {
        if (!line.startsWith('  BUDDY_ACCOUNT')) continue;
        final colon = line.indexOf(':');
        if (colon <= 0) continue;
        final key = line.substring(0, colon).trim();
        var value = line.substring(colon + 1).trim();
        if (value.startsWith("'")) value = value.substring(1);
        if (value.endsWith("'")) value = value.substring(0, value.length - 1);
        if (value.startsWith('{') && key != ref) kept[key] = value;
      }
    }
    kept[ref] = jsonEncode(cred);

    final buf = StringBuffer()
      ..writeln('version: 1')
      ..writeln('refs:');
    kept.forEach((k, v) => buf.writeln("  $k: '$v'"));
    buf.writeln('records: {}');

    credentialsFile.parent.createSync(recursive: true);
    credentialsFile.writeAsStringSync(buf.toString(), flush: true);
  }

  Future<(int, Map<String, Object?>?)> _request(
      String method, String url, Map<String, String> headers) async {
    try {
      final req = await _http.openUrl(method, Uri.parse(url));
      headers.forEach(req.headers.set);
      req.headers.contentType = ContentType.json;
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final text = await utf8.decoder.bind(resp).join();
      if (text.trim().isEmpty) return (resp.statusCode, null);
      final decoded = jsonDecode(text);
      return (resp.statusCode, decoded is Map ? _mapOf(decoded) : null);
    } on Object catch (e) {
      throw StateError('连不上 ${Uri.parse(url).host}：$e');
    }
  }

  static Map<String, Object?> _mapOf(Object? v) =>
      v is Map ? v.map((k, x) => MapEntry('$k', x)) : <String, Object?>{};

  static String _str(Map data, String key) {
    final v = data[key];
    if (v is String) return v.trim();
    if (v is num) return '$v';
    return '';
  }

  static num? _num(Object? v) {
    if (v is num) return v;
    if (v is String) return num.tryParse(v.trim());
    return null;
  }

  static int? _codeOf(Map<String, Object?>? body) {
    final v = body?['code'];
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  static String _msgOf(Map<String, Object?>? body) =>
      '${body?['message'] ?? body?['msg'] ?? ''}';

  static String _shortId() => DateTime.now().microsecondsSinceEpoch
      .toRadixString(36)
      .padLeft(8, '0')
      .substring(0, 8);

  void close() => _http.close(force: true);
}
