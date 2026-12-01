// 临时校验：同一章连读 12 次，**不再被掐断**，只会被催着写计划。
//
// 假上游每轮都要求 read_chapter(ch010)，第 13 轮才给结论。
// 期望：没有 stopped 事件；tool 回执里出现「连着 N 次只读不写」的提醒。
//
// 跑法：dart run tool/_no_streak.dart "../.runtime/probe-streak"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-streak' : args.first).absolute.path;
  Paths.homeOverride = home;

  final store = ProjectStore(Paths.projects);
  final book = store.get('streak') ?? store.create('streak');
  final b = store.get(book.id)!;
  if (b.chapters.length < 12) {
    for (var i = b.chapters.length; i < 12; i++) {
      final ch = store.addChapter(book.id, '第 ${i + 1} 章');
      store.writeChapter(book.id, ch.id, '他推开门。' * 200);
    }
  }
  stdout.writeln('[streak] 章数=${store.get(book.id)!.chapters.length}');

  var round = 0;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  srv.listen((req) async {
    await utf8.decoder.bind(req).join();
    round++;
    final frames = <String>[];
    if (round <= 12) {
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_r$round',
                      'type': 'function',
                      'function': {
                        'name': 'read_chapter',
                        'arguments': jsonEncode(
                            {'chapter_id': 'ch010', 'offset': '500'}),
                      },
                    }
                  ]
                }
              }
            ]
          })}\n\n');
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'tool_calls'
              }
            ]
          })}\n\n');
    } else {
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'ch010 读完了，结论如下。'},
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
            'usage': {'prompt_tokens': 100, 'completion_tokens': 10, 'total_tokens': 110}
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

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  var stopped = '';
  var nudges = 0;
  var reads = 0;
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '仔细看看 ch010',
    modelRef: 'fake/m',
  )) {
    if (e.type == 'tool_call') reads++;
    if (e.type == 'tool_result') {
      final pv = '${e.payload['preview']}';
      if (pv.contains('只读不写')) {
        nudges++;
        if (nudges <= 2) {
          stdout.writeln('[nudge] ${pv.split('\n').where((l) => l.contains('只读不写')).first}');
        }
      }
    }
    if (e.type == 'stopped') stopped = '${e.payload['reason']}';
  }
  llm.close();
  await srv.close(force: true);

  stdout.writeln('\n请求轮次=$round  工具调用=$reads  计划催促=$nudges');
  stdout.writeln('是否被掐断=${stopped.isEmpty ? '否' : '是：$stopped'}');
  final ok = stopped.isEmpty && reads >= 12 && nudges > 0;
  stdout.writeln(ok ? '✓ 通过（连读 12 次没被停，且一直在催计划）' : '✗ 未通过');
  exit(ok ? 0 : 1);
}
