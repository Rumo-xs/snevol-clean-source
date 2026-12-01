part of 'http_api.dart';

/// 进程内桥：让界面**不经过 socket** 直接调同一套路由。
///
/// 为什么用「假 HttpRequest」而不是另写一份分发：路由里塞满了业务判断
/// （401 边界、422 字段校验、422 vs 400、501 的说明……），重写一份必然走样。
/// 这里把请求/响应做成内存对象，`_route` 原样跑一遍 —— **本地调用与 HTTP 调用
/// 行为逐字节一致**，只是不再有端口、token、握手和那 1.3 秒的首连。
///
/// SSE 也一样：假响应的 add() 把帧塞进 StreamController，界面拿到的是 Stream。
class LocalEngine {
  LocalEngine(this.server);

  final EngineServer server;

  /// 普通请求。返回值与 HTTP 的 body 完全一致（Map/List），错误抛 [LocalError]。
  Future<Object?> call(String method, String path, {Object? body}) async {
    final (status, payload) = await _invoke(method, path, body);
    if (status >= 400) {
      if (payload is Map && payload['detail'] != null) {
        final d = payload['detail'];
        throw LocalError(status,
            d is List ? '${d.first['msg'] ?? d}' : '$d');
      }
      throw LocalError(status, '$payload');
    }
    return payload;
  }

  /// SSE 请求：把每一帧解析成 Map 推出来。
  Stream<Map<String, Object?>> stream(String method, String path,
      {Object? body}) async* {
    final req = _FakeRequest(method, _uri(path), body == null ? null : Uint8List.fromList(utf8.encode(jsonEncode(body))));
    final res = _FakeResponse();
    req._response = res;
    // 先跑路由，再边跑边把帧转出去
    final done = _dispatch(req);
    var got = false;
    await for (final f in res.frames()) {
      got = true;
      final v = jsonDecode(f);
      yield v is Map ? v.map((k, x) => MapEntry('$k', x)) : <String, Object?>{};
    }
    await done;
    // 一帧都没有 + 状态码是错的：说明路由直接拒了（401/404/501）。
    // 不抛的话调用方会拿到一个"空流"，看起来像"模型什么都没说"。
    if (!got && res.statusCode >= 400) {
      final body = res.jsonBody ?? const {};
      throw LocalError(res.statusCode, '${body['detail'] ?? res.statusCode}');
    }
  }

  Future<(int, Object?)> _invoke(String method, String path, Object? body) async {
    final req = _FakeRequest(method, _uri(path), body == null ? null : Uint8List.fromList(utf8.encode(jsonEncode(body))));
    final res = _FakeResponse();
    req._response = res;
    await _dispatch(req);
    return (res.statusCode, res.jsonBody);
  }

  Future<void> _dispatch(_FakeRequest req) async {
    try {
      final result = await server.routeForLocal(req);
      if (identical(result, EngineServer._sseHandled)) {
        req.response._finishSse();
        return;
      }
      req.response.json = result;
    } on ApiError catch (e) {
      req.response
        ..statusCode = e.status
        ..json = {'detail': e.detail};
    } on JethubError catch (e) {
      req.response
        ..statusCode = e.offline ? 503 : 400
        ..json = {'detail': e.message, 'code': e.code};
    } on LlmError catch (e) {
      req.response
        ..statusCode = (e.code == 'no_model' || e.code == 'no_key') ? 409 : 502
        ..json = {'detail': e.message, 'code': e.code};
    } on ArgumentError catch (e) {
      req.response
        ..statusCode = 400
        ..json = {'detail': '${e.message}'};
    } catch (e) {
      req.response
        ..statusCode = 500
        ..json = {'detail': '引擎内部错误：$e'};
    }
  }

  static Uri _uri(String path) => Uri.parse('http://local$path');
}

class LocalError implements Exception {
  LocalError(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => message;
}

// ---------------------------------------------------------------- 假的 HTTP 对象
//
// 只需要覆盖路由真正用到的那几个成员：method / uri / headers.value /
// Stream<List<int>> / response.{statusCode,headers,add,flush,close,done}。
// 其余交给 noSuchMethod —— 用到了会立刻抛，不会静默错。

class _FakeRequest extends Stream<Uint8List> implements HttpRequest {
  _FakeRequest(this.method, this.uri, this._body);

  @override
  final String method;

  @override
  final Uri uri;

  final Uint8List? _body;

  @override
  final HttpHeaders headers = _FakeHeaders();

  _FakeResponse? _response;

  @override
  _FakeResponse get response => _response!;

  @override
  StreamSubscription<Uint8List> listen(void Function(Uint8List event)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream<Uint8List>.fromIterable([_body ?? Uint8List(0)]).listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('本地桥不需要 ${invocation.memberName}');
}

class _FakeResponse implements HttpResponse {
  int statusCode = 200;

  @override
  final HttpHeaders headers = _FakeHeaders();

  final BytesBuilder _bytes = BytesBuilder();
  final List<String> _raw = [];
  final StreamController<String> _frames = StreamController<String>();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;
  bool _isSse = false;
  List<int> _carry = const [];

  Object? json;

  List<int> get bodyBytes => _bytes.toBytes();

  Map<String, Object?>? get jsonBody {
    // **不能直接 `as Map<String, Object?>`**：路由塞进来的常常是
    // `Map<String, dynamic>`（jsonDecode 的产物），它 `is Map` 为真，
    // 但泛型实参不匹配，强转会抛 `_Map<dynamic, dynamic> is not a subtype`。
    // 走 HTTP 时永远遇不到 —— 那条路会先序列化成 JSON 再解析回来；
    // 只有**进程内引擎**（双击 exe 的默认路径）才会命中，症状是
    // `/v1/prefs` 直接 500，而界面只显示"读配置失败"。
    if (json != null) {
      final v = json;
      return v is Map ? v.map((k, x) => MapEntry('$k', x)) : {'data': v};
    }
    if (_bytes.isEmpty) return null;
    try {
      final v = jsonDecode(utf8.decode(_bytes.toBytes()));
      return v is Map ? v.map((k, x) => MapEntry('$k', x)) : {'data': v};
    } catch (_) {
      return null;
    }
  }

  void _finishSse() {
    _isSse = true;
    // 帧在 add() 里已经逐条推给消费端了，这里只负责关闭。
    // 再遍历 _raw 补推一遍会让整轮事件重复一遍。
    if (!_frames.isClosed) _frames.close();
  }

  Stream<String> frames() => _frames.stream;

  @override
  void add(List<int> data) {
    if (!_isSse) _bytes.add(data);
    // 同样不能逐块独立解码：分片边界会切断多字节字符，解出 U+FFFD。
    // 这里同样保留半截字节，等下一块补齐。
    final merged = _carry.isEmpty ? data : <int>[..._carry, ...data];
    final cut = _utf8SafeCut(merged);
    _carry = cut < merged.length ? merged.sublist(cut) : <int>[];
    final text = utf8.decode(merged.sublist(0, cut), allowMalformed: true);
    // 一帧 = 一个 data: 行（本地桥只处理 SSE 的 data 帧）
    for (final line in const LineSplitter().convert(text)) {
      if (!line.startsWith('data:')) continue;
      final f = line.substring(5).trim();
      if (f.isEmpty) continue;
      _raw.add(f);
      // **必须立刻推给消费端**。
      // 原来只往 _raw 里攒，直到 _finishSse()/close() 才一次性倒出来 ——
      // 表现就是「整轮跑几十秒什么都没显示，结束瞬间全部爆出来」。
      // 内存桥是「边跑边转」的最后一道闸，闸关着，前面再怎么实时都没用。
      if (!_frames.isClosed) _frames.add(f);
    }
  }

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_frames.isClosed) await _frames.close();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('本地桥不需要 ${invocation.memberName}');
}

class _FakeHeaders implements HttpHeaders {
  final Map<String, List<String>> _h = {};

  @override
  String? value(String name) {
    final v = _h[name.toLowerCase()];
    return v == null || v.isEmpty ? null : v.first;
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _h[name.toLowerCase()] = ['$value'];
  }

  @override
  ContentType? get contentType {
    final v = value('content-type');
    return v == null ? null : ContentType.parse(v);
  }

  @override
  set contentType(ContentType? type) {
    if (type != null) _h['content-type'] = ['$type'];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('本地桥不需要 ${invocation.memberName}');
}

/// 返回可安全解码的字节长度：末尾不完整的 UTF-8 字符留给下一块。
int _utf8SafeCut(List<int> b) {
  if (b.isEmpty) return 0;
  for (var back = 1; back <= 4 && back <= b.length; back++) {
    final c = b[b.length - back];
    if (c < 0x80) return b.length;
    if (c >= 0xC0) {
      final need = c >= 0xF0 ? 4 : (c >= 0xE0 ? 3 : 2);
      return back >= need ? b.length : b.length - back;
    }
  }
  return b.length;
}
