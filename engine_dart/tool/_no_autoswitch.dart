// 临时校验：默认**不自动换模型**，且拒答句不进历史。
//
// 对应 2026-11-15 18:27 那张截图：账单里冒出 trae/qodercn/hy4，
// 界面上还挂着一句独立的 "Sorry, I can't respond..."。
//
// 跑法：dart run tool/_no_autoswitch.dart "../.runtime/probe-noauto"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home = Directory(
          args.isEmpty ? '../.runtime/probe-noauto' : args.first)
      .absolute
      .path;
  Paths.homeOverride = home;
  var rounds = 0;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  srv.listen((req) async {
    await utf8.decoder.bind(req).join();
    rounds++;
    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    req.response.add(utf8.encode(
      'data: ${jsonEncode({
        'choices': [
          {
            'delta': {'content': "Sorry, I can't respond to this question."},
            'finish_reason': null
          }
        ]
      })}\n\n'
      'data: ${jsonEncode({
        'choices': [
          {
            'delta': {},
            'finish_reason': 'stop'
          }
        ]
      })}\n\n'
      'data: [DONE]\n\n',
    ));
    await req.response.close();
  });

  final dir = Directory(Paths.userProviderDirs.first)..createSync(recursive: true);
  File('${dir.path}/fake.json').writeAsStringSync(jsonEncode({
    'id': 'fake',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:$port/v1',
    'models': [
      for (final id in ['a', 'b'])
        {
          'id': id,
          'api_id': id,
          'caps': ['chat', 'long_form', 'tools'],
          'ctx_in': 64000,
          'ctx_out': 4096,
        }
    ],
    'auth': {'key_ref': 'FAKE_API_KEY'},
    'quirks': {'stream_usage': true},
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'x'}));

  final store = ProjectStore(Paths.projects);
  final book = store.get('na') ?? store.create('na');
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm, registry: reg);

  var retries = 0;
  var finalText = '';
  var cut = '';
  var streamedLeak = false;
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '把这一段续写下去',
    modelRef: 'fake/a',
  )) {
    if (e.type == 'gate_retry') retries++;
    if (e.type == 'delta' &&
        '${e.payload['content']}'.contains("Sorry, I can't respond")) {
      streamedLeak = true;
    }
    if (e.type == 'final') {
      finalText = '${e.payload['content']}';
      cut = '${e.payload['cut'] ?? ''}';
    }
  }
  llm.close();
  await srv.close(force: true);

  // 历史落盘
  var historyLeak = false;
  final turns = File('${store.root}/${book.id}/chat/turns.jsonl');
  if (turns.existsSync()) {
    for (final l in turns.readAsLinesSync()) {
      if (l.contains("Sorry, I can't respond")) historyLeak = true;
    }
  }

  stdout.writeln('请求轮次=$rounds（应为 1）  自动换模型次数=$retries（应为 0）');
  stdout.writeln('流式漏出拒答句=$streamedLeak（应为 false）');
  stdout.writeln('历史里残留拒答句=$historyLeak（应为 false）');
  stdout.writeln('cut=$cut');
  stdout.writeln('final=$finalText');

  final ok = rounds == 1 &&
      retries == 0 &&
      !streamedLeak &&
      !historyLeak &&
      !finalText.contains('Sorry');
  stdout.writeln(ok ? '\n✓ 通过' : '\n✗ 未通过');
  exit(ok ? 0 : 1);
}
