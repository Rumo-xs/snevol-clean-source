// HTTP 层验收：把 Python 压测里那几条「用户真会遇到」的用例搬到 Dart 侧。
//
// 直接对位 tests/stress/t15_http.py 的判据，方便两个实现对照：
//   鉴权边界 / 并发保存不串 / 同名建书 / 8MB 上限 / 畸形 JSON / URL 穿越 / 删除后读
//
//   dart run bin/httptest.dart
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

class Resp {
  Resp(this.status, this.body);
  final int status;
  final Object? body;

  String get text => body is Map ? '${(body as Map)['detail'] ?? body}' : '$body';
}

final HttpClient _client = HttpClient()
  ..maxConnectionsPerHost = 32
  ..idleTimeout = const Duration(seconds: 30);

Future<Resp> call(String method, String path,
    {Object? body, String? token}) async {
  final req = await _client.openUrl(method, Uri.parse('http://127.0.0.1:$_port$path'));
  if (token != null) req.headers.set('x-snevol-token', token);
  if (body != null) {
    final bytes = utf8.encode(jsonEncode(body));
    req.headers.contentType = ContentType.json;
    req.headers.contentLength = bytes.length;
    req.add(bytes);
  } else if (method == 'POST' || method == 'PUT') {
    req.headers.contentLength = 0;
  }
  final res = await req.close();
  final raw = await utf8.decoder.bind(res).join();
  Object? parsed;
  try {
    parsed = raw.isEmpty ? null : jsonDecode(raw);
  } on FormatException {
    parsed = raw;
  }
  return Resp(res.statusCode, parsed);
}

late int _port;
const _token = '<DEV_TOKEN_PLACEHOLDER>';

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-http-');
  final store = ProjectStore(tmp.path);
  final server = EngineServer(token: _token, store: store);
  await server.start();
  _port = server.boundPort;

  try {
    // ---- 鉴权边界
    final health = await call('GET', '/health');
    check('鉴权/健康检查放行', health.status == 200 && (health.body as Map)['ok'] == true,
        '${health.status}');
    final noToken = await call('GET', '/v1/projects');
    check('鉴权/无 token 401', noToken.status == 401, '${noToken.status}');
    final badToken = await call('GET', '/v1/projects', token: 'wrong');
    check('鉴权/错 token 401', badToken.status == 401, '${badToken.status}');

    // ---- 建书
    final created = await call('POST', '/v1/projects',
        body: {'title': '归墟', 'premise': '一个人回到旧宅。'}, token: _token);
    check('建书/成功', created.status == 200, '${created.status}');
    final pid = ((created.body as Map)['project'] as Map)['id'] as String;
    check('建书/目录名即书名', pid == '归墟', pid);

    final again = await call('POST', '/v1/projects', body: {'title': '归墟'}, token: _token);
    final pid2 = ((again.body as Map)['project'] as Map)['id'] as String;
    check('建书/同名顺延', pid2 == '归墟-2', pid2);

    final empty = await call('POST', '/v1/projects', body: {'title': '  '}, token: _token);
    check('建书/空书名 400', empty.status == 400, '${empty.status}');

    // ---- 章节
    final added = await call('POST', '/v1/projects/$pid/chapters',
        body: {'title': '第一章 起点'}, token: _token);
    final cid = ((added.body as Map)['chapter'] as Map)['id'] as String;
    check('章节/新建', added.status == 200 && cid == 'ch001', '$cid');

    final full = '他推开门，屋里没有人。${'字' * 780}';
    final saved = await call('PUT', '/v1/projects/$pid/chapters/$cid',
        body: {'content': full}, token: _token);
    check('章节/保存', saved.status == 200, '${saved.status}');

    final readBack = await call('GET', '/v1/projects/$pid/chapters/$cid', token: _token);
    check('章节/读回一致', (readBack.body as Map)['content'] == full);

    // ---- 并发保存：30 个章节同时写，内容不能串
    final cids = <String>[];
    for (var i = 0; i < 30; i++) {
      final r = await call('POST', '/v1/projects/$pid/chapters',
          body: {'title': '批量 $i'}, token: _token);
      cids.add(((r.body as Map)['chapter'] as Map)['id'] as String);
    }
    final results = await Future.wait([
      for (var i = 0; i < cids.length; i++)
        call('PUT', '/v1/projects/$pid/chapters/${cids[i]}',
            body: {'content': '${i.toString().padLeft(2, '0')}-${'字' * 300}'},
            token: _token),
    ]);
    check('并发/30 路全 200', results.every((r) => r.status == 200),
        results.where((r) => r.status != 200).map((r) => r.status).join(','));
    var crossed = 0;
    for (var i = 0; i < cids.length; i++) {
      final r = await call('GET', '/v1/projects/$pid/chapters/${cids[i]}', token: _token);
      final content = (r.body as Map)['content'] as String;
      if (!content.startsWith(i.toString().padLeft(2, '0'))) crossed++;
    }
    check('并发/内容不串', crossed == 0, '$crossed 个串了');

    // ---- 8MB 上限：超限 400，且原文不被污染
    final huge = '字' * (9 * 1024 * 1024 ~/ 3);
    final tooBig = await call('PUT', '/v1/projects/$pid/chapters/$cid',
        body: {'content': huge}, token: _token);
    check('体积/超限 400', tooBig.status == 400, '${tooBig.status}');
    final stillOk = await call('GET', '/v1/projects/$pid/chapters/$cid', token: _token);
    check('体积/原文未被污染', (stillOk.body as Map)['content'] == full);

    // ---- 畸形 JSON / 类型不对
    final bad = await callRaw('POST', '/v1/projects', '{not json', _token);
    check('坏请求/畸形 JSON 400', bad.status == 400, '${bad.status}');
    final wrongType = await call('POST', '/v1/projects', body: {'title': 123}, token: _token);
    check('坏请求/数字书名 422', wrongType.status == 422, '${wrongType.status}');
    final missing = await call('POST', '/v1/projects', body: {'premise': 'x'}, token: _token);
    check('坏请求/缺书名 422', missing.status == 422, '${missing.status}');
    final badContent = await call('PUT', '/v1/projects/$pid/chapters/$cid',
        body: {'content': 456}, token: _token);
    check('坏请求/正文类型不对 422', badContent.status == 422, '${badContent.status}');

    // ---- URL 穿越
    final traversal = await call('GET', '/v1/projects/..%2F..%2Fetc', token: _token);
    check('穿越/项目 404', traversal.status == 404, '${traversal.status}');
    final reserved = await call('GET', '/v1/projects/CON', token: _token);
    check('穿越/保留名 404', reserved.status == 404, '${reserved.status}');
    final badCid = await call('GET', '/v1/projects/$pid/chapters/..%5C..%5Cproject',
        token: _token);
    check('穿越/章节 id 400', badCid.status == 400, '${badCid.status}');

    // ---- 删除
    final del = await call('DELETE', '/v1/projects/$pid/chapters/$cid', token: _token);
    check('删除/成功', del.status == 200, '${del.status}');
    final gone = await call('GET', '/v1/projects/$pid/chapters/$cid', token: _token);
    check('删除/再读为空', gone.status == 200 && (gone.body as Map)['content'] == '',
        '${gone.status}');
    final delAgain = await call('DELETE', '/v1/projects/$pid/chapters/$cid', token: _token);
    check('删除/重复删 404', delAgain.status == 404, '${delAgain.status}');
    // ---- 进程级任务台账接口（2026-11-20 补）
    final job = server.jobStore.start(pid, '写第1章');
    server.jobStore.step(job, {
      'type': 'tool_result',
      'name': 'write_chapter',
      'preview': 'ch001 写入 3200 字',
      'chars': 3200,
    });
    final jobs = await call('GET', '/v1/projects/$pid/jobs', token: _token);
    check('台账/列表 200', jobs.status == 200, '${jobs.status}');
    final jb = jobs.body as Map;
    check('台账/有 active', (jb['active'] as Map?)?['id'] == job.id);
    check('台账/steps 是数组', (jb['active'] as Map?)?['steps'] is List);
    final active = await call('GET', '/v1/projects/$pid/jobs/active', token: _token);
    check('台账/active 路由不被当 id', active.status == 200, '${active.status}');
    check('台账/active 内容一致',
        (active.body as Map)['active']?['id'] == job.id);
    final one = await call('GET', '/v1/projects/$pid/jobs/${job.id}', token: _token);
    check('台账/单任务 200', one.status == 200, '${one.status}');
    final miss = await call('GET', '/v1/projects/$pid/jobs/j-not-exist', token: _token);
    check('台账/不存在 404', miss.status == 404, '${miss.status}');
  } finally {
    _client.close(force: true);
    await server.stop();
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 偶尔删不掉临时目录，无所谓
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

/// 发一段原始文本（用来制造畸形 JSON）。
Future<Resp> callRaw(String method, String path, String raw, String token) async {
  final req = await _client.openUrl(method, Uri.parse('http://127.0.0.1:$_port$path'));
  req.headers.set('x-snevol-token', token);
  final bytes = utf8.encode(raw);
  req.headers.contentType = ContentType.json;
  req.headers.contentLength = bytes.length;
  req.add(bytes);
  final res = await req.close();
  final text = await utf8.decoder.bind(res).join();
  Object? parsed;
  try {
    parsed = text.isEmpty ? null : jsonDecode(text);
  } on FormatException {
    parsed = text;
  }
  return Resp(res.statusCode, parsed);
}
