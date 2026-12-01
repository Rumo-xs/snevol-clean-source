// 临时校验：平台门（正文被换成固定英文、usage 缺失）会不会自动换模型重试。
//
// 假上游第 1 次吐那句固定英文且**不发 usage**，第 2 次吐正常文本带 usage。
// 跑法：dart run tool/_gate_e2e.dart "../.runtime/probe-gate"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-gate' : args.first).absolute.path;
  Paths.homeOverride = home;
  var round = 0;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;

  srv.listen((req) async {
    await utf8.decoder.bind(req).join(); // 丢掉请求体
    round++;
    final frames = <String>[];
    if (round == 1) {
      // 平台门：固定英文、finish=stop、**不给 usage**
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': "Sorry, I can't respond to this question."},
                'finish_reason': null
              }
            ]
          })}\n\n');
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ]
          })}\n\n');
    } else {
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': '这一段改成南依柠先开口，苏屹只应了半句。'},
                'finish_reason': null
              }
            ]
          })}\n\n');
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ],
            'usage': {
              'prompt_tokens': 1200,
              'completion_tokens': 24,
              'total_tokens': 1224
            }
          })}\n\n');
    }
    frames.add('data: [DONE]\n\n');
    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    req.response.add(utf8.encode(frames.join()));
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
        'caps': ['chat', 'long_form', 'tools'],
        'ctx_in': 32000,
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
  final book = store.get('gate') ?? store.create('gate');
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  var retried = false;
  var cut = '';
  var finalText = '';
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '把这一段改得更有张力',
    modelRef: 'fake/m',
  )) {
    if (e.type == 'gate_retry') {
      retried = true;
      stdout.writeln('[gate_retry] from=${e.payload['from']} to=${e.payload['to']}');
    }
    if (e.type == 'warning') {
      stdout.writeln('[warning] ${e.payload['kind']} ${e.payload['message']}');
    }
    if (e.type == 'final') {
      finalText = '${e.payload['content']}';
      cut = '${e.payload['cut'] ?? ''}';
    }
  }
  llm.close();
  await srv.close(force: true);

  stdout.writeln('\n请求轮次=$round');
  stdout.writeln('自动换模型重试=${retried ? '是' : '否'}');
  stdout.writeln('最终 cut=${cut.isEmpty ? '(无)' : cut}');
  stdout.writeln('最终正文=$finalText');
  stdout.writeln(retried && cut.isEmpty && round == 2 ? '\n✓ 通过' : '\n✗ 未通过');
  exit(retried && cut.isEmpty && round == 2 ? 0 : 1);
}
