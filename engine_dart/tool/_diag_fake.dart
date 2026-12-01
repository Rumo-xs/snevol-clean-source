// 临时探针：验证「上游不发 [DONE] 就关连接」能被识别成 end=eof / cut=eof_no_done。
//
// 不需要真网关，自己起一个假 SSE 上游。这正是旧代码最危险的一条路：
// HTTP 200、流正常结束、没有任何异常 —— 调用方拿到的和「说完」一模一样。
//
// 跑法：dart run tool/_diag_fake.dart
import 'dart:convert';
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';

Future<void> main(List<String> args) async {
  final home = args.isEmpty ? '../.runtime/probe-fake' : args.first;
  Paths.homeOverride = Directory(home).absolute.path;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  stdout.writeln('[fake] 假上游 http://127.0.0.1:$port/v1');

  srv.listen((req) async {
    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    final body = StringBuffer()
      ..write('data: {"choices":[{"delta":{"content":"'
          '他伸手把门带上。走廊里只剩下呼吸声，她靠在墙上，抬眼看他。"}}]}\n\n');
    // 半句话收尾，且**不发 [DONE]**，直接关连接 —— 断流的真实形态
    body.write('data: {"choices":[{"delta":{"content":"他说：\\"别"}}]}\n\n');
    req.response.add(utf8.encode(body.toString()));
    await req.response.flush();
    await req.response.close();
  });

  final dir = Directory(Paths.userProviderDirs.first)..createSync(recursive: true);
  File('${dir.path}/fake.json').writeAsStringSync(jsonEncode({
    'id': 'fake',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:$port/v1',
    'models': [
      {
        'id': 'm',
        'api_id': 'm',
        'caps': ['chat', 'long_form'],
        'ctx_in': 8000,
        'ctx_out': 4096,
      }
    ],
    'auth': {'key_ref': 'FAKE_API_KEY'},
    'quirks': {'stream_usage': false},
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'x'}));

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final usage = UsageLog('${Paths.data}/usage.jsonl');
  final llm = LlmClient(registry: reg, usage: usage);

  // 先自己读一遍原始字节：确认假上游吐的东西和 `sseData` 的期望一致。
  final readClient = HttpClient();
  final readResp = await (await readClient.postUrl(
          Uri.parse('http://127.0.0.1:$port/v1/chat/completions')))
      .close();
  final bytes = await readResp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
  final rawBody = utf8.decode(bytes, allowMalformed: true);
  stdout.writeln('[fake] 回读 status=${readResp.statusCode} '
      'len=${readResp.contentLength} body=${rawBody.replaceAll('\n', '⏎')}');
  readClient.close(force: true);

  final buf = StringBuffer();
  LlmReply? reply;
  await for (final d in llm.stream(
    modelRef: 'fake/m',
    messages: [
      {'role': 'user', 'content': '写一段'}
    ],
    purpose: 'probe.fake',
  )) {
    if (d.text.isNotEmpty) buf.write(d.text);
    if (d.reply != null) reply = d.reply;
    if (d.error != null) stdout.writeln('  error=${d.error!.message}');
  }
  final r = reply;
  stdout.writeln('  收到 ${buf.length} 字，结尾=${buf.toString().replaceAll('\n', '')}');
  if (r != null) {
    stdout.writeln('  finish="${r.finish}" diag: ${r.diag?.brief}');
    stdout.writeln('  cutReason: ${r.diag?.cutReason(r.content) ?? '(完整)'}');
  }
  llm.close();
  await srv.close(force: true);
  stdout.writeln('\n--- usage 末行 ---');
  final lines = File('${Paths.data}/usage.jsonl').readAsLinesSync();
  stdout.writeln(lines.last);
}
