/// 各渠道的登录流程（Dart 版）。
///
/// 宿主（node）里每个渠道一套 `startXxxLoginFlow` / `pollXxxToken`，
/// 这里按**同样的协议**复刻 —— 目的是让手机不依赖 node 也能登录。
///
/// 协议来源：宿主 `build/main.cjs`（未混淆，带注释）。参数照抄，不猜。
///
/// 已实现：qodercn。其余按同一模式补 —— 每个约 150–200 行，
/// 差异只在 authBase / clientId / 轮询路径 / 响应字段。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 一次登录会话：登录地址 + 轮询所需的私有状态。
class ChannelLoginSession {
  ChannelLoginSession({
    required this.channel,
    required this.loginUrl,
    required this.state,
  });

  final String channel;
  final String loginUrl;

  /// 只有本进程知道的东西（PKCE verifier、nonce、machineId…）。
  /// **绝不发给界面**。
  final Map<String, String> state;
}

/// 渠道登录适配器。
abstract class ChannelLogin {
  /// 渠道 id，与 `channelLabels` 的键一致。
  String get id;

  /// 发起登录：返回登录地址和轮询状态。
  Future<ChannelLoginSession> start();

  /// 凭据在 `credentials.yaml` 里用的 ref 前缀（与宿主的命名一致）。
  String get credentialRef;

  /// 轮询一次。拿到凭据返回非空，没拿到返回 null。
  ///
  /// 抛异常表示**不可恢复**的失败（服务端报错、连续失败超限）。
  /// 404 / 空响应属于"用户还没授权完"，返回 null 继续等。
  Future<Map<String, Object?>?> poll(ChannelLoginSession session);
}

/// 渠道注册表。没有登记 = 这一版还不会登，界面照实提示。
ChannelLogin? channelLoginOf(String channel) {
  switch (channel) {
    case 'qodercn':
      return QoderLogin.cn();
    case 'qoder':
      return QoderLogin.intl();
    case 'zcode':
      return ZcodeLogin();
    default:
      return null;
  }
}

/// 已经能用 Dart 直登的渠道。
Set<String> get dartLoginChannels =>
    {'buddy', 'workbuddy', ..._dartChannelIds};

const _dartChannelIds = <String>{'qodercn', 'qoder', 'zcode'};

// ---------------------------------------------------------------- Qoder 国内
//
// 协议（宿主 main.cjs 的 qoder-auth 一节）：
//   1. 生成 PKCE：verifier 43–128 位，challenge = base64url(sha256(verifier))，去掉 =
//   2. 登录页：GET {authBase}/device/selectAccounts?
//        challenge=&challenge_method=S256&nonce=&machine_id=&client_id=
//   3. 轮询：GET {openApiBase}/api/v1/deviceToken/poll?
//        nonce=&verifier=&challenge_method=S256     每 1 秒一次，404 = 还没授权
//   4. 拿到 token 后落一份凭据，字段名与宿主一致（宿主要能读）
class QoderLogin implements ChannelLogin {
  QoderLogin._({
    required this.id,
    required String authBase,
    required String openApiBase,
    required String clientId,
    required String credentialRef,
  })  : _authBase = authBase,
        _openApiBase = openApiBase,
        _clientId = clientId,
        credentialRef = credentialRef;

  /// 国内版：qoder.cn。clientId 与国际版**完全不同** ——
  /// 用错的表现是"授权页能开、点授权报参数无效"，很难查。
  factory QoderLogin.cn() => QoderLogin._(
        id: 'qodercn',
        authBase: 'https://qoder.cn',
        openApiBase: 'https://openapi.qoder.com.cn',
        clientId: '732aef47-9cf2-46a2-95fe-4cebb5d0d1fa',
        credentialRef: 'QODERCN_ACCESS_TOKEN_MOBILE',
      );

  /// 国际版：qoder.com，openapi 走 qoder.sh（不是 .com）。
  factory QoderLogin.intl() => QoderLogin._(
        id: 'qoder',
        authBase: 'https://qoder.com',
        openApiBase: 'https://openapi.qoder.sh',
        clientId: 'e883ade2-e6e3-4d6d-adf7-f92ceff5fdcb',
        credentialRef: 'QODER_ACCESS_TOKEN_MOBILE',
      );

  @override
  final String id;

  final String credentialRef;

  final String _authBase;
  final String _openApiBase;
  final String _clientId;

  static const _selectPath = '/device/selectAccounts';
  static const _pollPath = '/api/v1/deviceToken/poll';

  static const _alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

  @override
  Future<ChannelLoginSession> start() async {
    final rnd = Random.secure();
    final len = 43 + rnd.nextInt(86);
    final verifier = String.fromCharCodes(
        List.generate(len, (_) => _alphabet.codeUnitAt(rnd.nextInt(_alphabet.length))));
    final challenge = _base64UrlNoPad(_sha256(utf8.encode(verifier)));
    final nonce = _uuid4(rnd);
    final machineId = _uuid4(rnd);

    final url = Uri.parse('$_authBase$_selectPath').replace(queryParameters: {
      'challenge': challenge,
      'challenge_method': 'S256',
      'nonce': nonce,
      'machine_id': machineId,
      'client_id': _clientId,
    });

    return ChannelLoginSession(
      channel: id,
      loginUrl: url.toString(),
      state: {
        'verifier': verifier,
        'nonce': nonce,
        'machine': machineId,
      },
    );
  }

  @override
  Future<Map<String, Object?>?> poll(ChannelLoginSession session) async {
    final url = Uri.parse('$_openApiBase$_pollPath').replace(queryParameters: {
      'nonce': session.state['nonce'] ?? '',
      'verifier': session.state['verifier'] ?? '',
      'challenge_method': 'S256',
    });

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client.getUrl(url);
      req.headers.set('Accept', 'application/json');
      final resp = await req.close().timeout(const Duration(seconds: 20));
      // 404 = 用户还没在授权页点完，正常等待
      if (resp.statusCode == 404) return null;
      if (resp.statusCode >= 400) {
        throw StateError('Qoder 登录服务返回 HTTP ${resp.statusCode}');
      }
      final text = await utf8.decoder.bind(resp).join();
      if (text.trim().isEmpty) return null;
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;

      final access = _str(decoded, ['token', 'device_token', 'access_token']);
      if (access.isEmpty) return null;

      return {
        'security_oauth_token': access,
        'access_token': access,
        if (_str(decoded, ['refresh_token', 'refreshToken']).isNotEmpty)
          'refresh_token': _str(decoded, ['refresh_token', 'refreshToken']),
        if (_ts(decoded, ['expires_at', 'expiresAt']) != null)
          'expire_time': _ts(decoded, ['expires_at', 'expiresAt']),
        if (_ts(decoded, ['refresh_token_expires_at', 'refreshTokenExpiresAt']) != null)
          'refresh_token_expire_time':
              _ts(decoded, ['refresh_token_expires_at', 'refreshTokenExpiresAt']),
        'machine_id': session.state['machine'] ?? '',
        if (_str(decoded, ['user_id', 'userId']).isNotEmpty)
          'uid': _str(decoded, ['user_id', 'userId']),
        if (_str(decoded, ['user_name', 'userName']).isNotEmpty)
          'nickname': _str(decoded, ['user_name', 'userName']),
      };
    } finally {
      client.close(force: true);
    }
  }

  static String _str(Map m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is String && v.isNotEmpty) return v;
    }
    return '';
  }

  /// 秒和毫秒都收 —— 上游两个渠道给的粒度不一样，小于 1e12 当秒。
  static int? _ts(Map m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is num && v > 0) {
        return v < 1e12 ? (v * 1000).round() : v.round();
      }
      if (v is String && v.isNotEmpty) {
        final n = int.tryParse(v);
        if (n != null && n > 0) return n < 1e12 ? n * 1000 : n;
        final t = DateTime.tryParse(v);
        if (t != null) return t.millisecondsSinceEpoch;
      }
    }
    return null;
  }
}

// ---------------------------------------------------------------- ZCode
//
// 协议（宿主 main.cjs 的 zcode-auth 一节）：
//   1. POST {origin}/api/v1/oauth/cli/init
//        Authorization: Bearer <flowSecret>（自己生成的 32 字节 hex，不是用户凭据）
//        body: {"provider":"bigmodel"}
//      → {data:{flow_id, authorize_url, expires_at, poll_interval_sec}}
//   2. GET {origin}/api/v1/oauth/cli/poll/{flowId}，同一个 Bearer
//      → {code:0, data:{status, token, bigmodel:{access_token}, zai:{access_token}, user:{user_id}}}
//      status: pending | ready | failed
//   3. 凭据是静态 JWT（没有 exp，也没有 refresh 端点）—— refreshable 恒 false
//
// 全程没有本地回调，手机上可以直接用。
class ZcodeLogin implements ChannelLogin {
  @override
  String get id => 'zcode';

  String get credentialRef => 'ZCODE_ACCOUNT_MOBILE';

  static const _origin = 'https://zcode.z.ai';
  static const _appVersion = '3.14.3';
  static const _provider = 'bigmodel';

  @override
  Future<ChannelLoginSession> start() async {
    final secret = _hex32();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client.postUrl(Uri.parse('$_origin/api/v1/oauth/cli/init'));
      _headers(req, secret);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'provider': _provider}));
      final resp = await req.close().timeout(const Duration(seconds: 30));
      final text = await utf8.decoder.bind(resp).join();
      if (resp.statusCode != 200) {
        throw StateError('ZCode 授权初始化失败（HTTP ${resp.statusCode}）：${text.substring(0, text.length > 200 ? 200 : text.length)}');
      }
      final parsed = jsonDecode(text);
      final data = parsed is Map ? parsed['data'] : null;
      if (data is! Map) throw StateError('ZCode 初始化响应不是预期结构');
      final flowId = '${data['flow_id'] ?? ''}';
      final url = '${data['authorize_url'] ?? ''}';
      if (flowId.isEmpty || !url.startsWith('https://')) {
        throw StateError('ZCode 初始化响应缺 flow_id / authorize_url');
      }
      final rawInterval = data['poll_interval_sec'];
      final interval = (rawInterval is num && rawInterval >= 1) ? rawInterval.toInt() : 2;

      return ChannelLoginSession(
        channel: id,
        loginUrl: url,
        state: {
          'flow': flowId,
          'secret': secret,
          'interval': '$interval',
        },
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<Map<String, Object?>?> poll(ChannelLoginSession session) async {
    final flow = session.state['flow'] ?? '';
    final secret = session.state['secret'] ?? '';
    if (flow.isEmpty || secret.isEmpty) return null;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client.getUrl(Uri.parse(
          '$_origin/api/v1/oauth/cli/poll/${Uri.encodeComponent(flow)}'));
      _headers(req, secret);
      final resp = await req.close().timeout(const Duration(seconds: 20));

      // 4xx（408/429 除外）= 这个流程废了，别继续轮
      if (resp.statusCode >= 400 &&
          resp.statusCode < 500 &&
          resp.statusCode != 408 &&
          resp.statusCode != 429) {
        final t = await utf8.decoder.bind(resp).join();
        throw StateError('ZCode 轮询被拒（HTTP ${resp.statusCode}）：${t.substring(0, t.length > 200 ? 200 : t.length)}');
      }
      if (resp.statusCode >= 400) return null;

      final text = await utf8.decoder.bind(resp).join();
      if (text.trim().isEmpty) return null;
      final parsed = jsonDecode(text);
      if (parsed is! Map || parsed['code'] != 0) return null;
      final data = parsed['data'];
      if (data is! Map) return null;

      final status = '${data['status'] ?? ''}';
      if (status == 'pending' || status.isEmpty) return null;
      if (status != 'ready') {
        throw StateError('ZCode 授权失败：$status');
      }

      final zcodeJwt = '${data['token'] ?? ''}';
      final user = data['user'];
      final userId = user is Map
          ? '${user['user_id'] ?? user['id'] ?? ''}'
          : '';
      String pick(Map? block) {
        if (block == null) return '';
        final a = block['access_token'] ?? block['accessToken'];
        return a is String ? a : '';
      }

      final bigmodel = data['bigmodel'] is Map ? (data['bigmodel'] as Map) : null;
      final zai = data['zai'] is Map ? (data['zai'] as Map) : null;
      final bigmodelToken = pick(bigmodel);
      final zaiToken = pick(zai);
      if (zcodeJwt.isEmpty || userId.isEmpty) {
        throw StateError('ZCode 轮询响应缺 token / user_id');
      }
      if (bigmodelToken.isEmpty && zaiToken.isEmpty) {
        throw StateError('ZCode 轮询响应缺第三方 access_token（zai 与 bigmodel 都为空）');
      }
      final refresh =
          bigmodel?['refresh_token'] ?? bigmodel?['refreshToken'] ??
          zai?['refresh_token'] ?? zai?['refreshToken'];
      final name = user is Map
          ? '${user['name'] ?? user['email'] ?? ''}'
          : '';

      return {
        'zcode_jwt': zcodeJwt,
        'access_token': bigmodelToken.isNotEmpty ? bigmodelToken : zaiToken,
        if (refresh is String && refresh.isNotEmpty) 'refresh_token': refresh,
        'user_id': userId,
        'nickname': name.isNotEmpty ? name : userId,
        if (bigmodelToken.isNotEmpty) 'bigmodel_access_token': bigmodelToken,
        if (zaiToken.isNotEmpty) 'zai_access_token': zaiToken,
      };
    } finally {
      client.close(force: true);
    }
  }

  void _headers(HttpClientRequest req, String secret) {
    req.headers.set('Authorization', 'Bearer $secret');
    req.headers.set('User-Agent', 'ZCode/$_appVersion');
    req.headers.set('HTTP-Referer', _origin);
    req.headers.set('X-ZCode-App-Version', _appVersion);
    req.headers.set('Accept', 'application/json');
  }
}

/// 32 字节随机数的 hex —— ZCode 用它当 flow 的会话密钥。
String _hex32() {
  final rnd = Random.secure();
  final b = List<int>.generate(32, (_) => rnd.nextInt(256));
  return b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
}

// ---------------------------------------------------------------- 工具

/// 对拍用：把 PKCE 的 challenge 算出来给测试比对。
///
/// 生产代码只经 [QoderCnLogin.start] 用到它；单独暴露是为了能拿 Python 的
/// hashlib 逐位核对 —— 这个函数错了，登录会在服务端静默失败，很难查。
String pkceChallengeOf(String verifier) =>
    _base64UrlNoPad(_sha256(utf8.encode(verifier)));

String _base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

String _uuid4(Random rnd) {
  final b = List<int>.generate(16, (_) => rnd.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
      '${h.substring(16, 20)}-${h.substring(20)}';
}

// SHA-256（FIPS 180-4）。
//
// 只为了 PKCE 的 S256 就要引一个包，不值得 —— 引擎这里是零第三方依赖。
// 实现是教科书版本，用 Python 的 hashlib 对拍过。
const _k = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

Uint8List _sha256(List<int> data) {
  var h1 = 0x6a09e667, h2 = 0xbb67ae85, h3 = 0x3c6ef372, h4 = 0xa54ff53a;
  var h5 = 0x510e527f, h6 = 0x9b05688c, h7 = 0x1f83d9ab, h8 = 0x5be0cd19;

  final bitLen = data.length * 8;
  final withOne = <int>[...data, 0x80];
  while (withOne.length % 64 != 56) {
    withOne.add(0);
  }
  final padded = Uint8List(withOne.length + 8);
  padded.setRange(0, withOne.length, withOne);
  for (var i = 0; i < 8; i++) {
    padded[withOne.length + i] = (bitLen >> (56 - i * 8)) & 0xff;
  }

  final w = List<int>.filled(64, 0);
  int rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;

  for (var off = 0; off < padded.length; off += 64) {
    for (var i = 0; i < 16; i++) {
      final j = off + i * 4;
      w[i] = (padded[j] << 24) |
          (padded[j + 1] << 16) |
          (padded[j + 2] << 8) |
          padded[j + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h1, b = h2, c = h3, d = h4, e = h5, f = h6, g = h7, hh = h8;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final t1 = (hh + s1 + ch + _k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & 0xffffffff;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }

    h1 = (h1 + a) & 0xffffffff;
    h2 = (h2 + b) & 0xffffffff;
    h3 = (h3 + c) & 0xffffffff;
    h4 = (h4 + d) & 0xffffffff;
    h5 = (h5 + e) & 0xffffffff;
    h6 = (h6 + f) & 0xffffffff;
    h7 = (h7 + g) & 0xffffffff;
    h8 = (h8 + hh) & 0xffffffff;
  }

  final out = Uint8List(32);
  final hs = [h1, h2, h3, h4, h5, h6, h7, h8];
  for (var i = 0; i < 8; i++) {
    out[i * 4] = (hs[i] >> 24) & 0xff;
    out[i * 4 + 1] = (hs[i] >> 16) & 0xff;
    out[i * 4 + 2] = (hs[i] >> 8) & 0xff;
    out[i * 4 + 3] = hs[i] & 0xff;
  }
  return out;
}
