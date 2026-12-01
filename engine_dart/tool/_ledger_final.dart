// 临时校验：改了东西但模型最后一句空话，**不能显示成「输出不完整 0 字」**。
//
// 假上游：第 1 轮发一个 write_chapter(patch)，之后每轮都返回空（in 0 / out 0）。
// 期望 final 用台账兜底，说出「改了哪几章、各多少字」。
//
// 跑法：dart run tool/_ledger_final.dart "../.runtime/probe-led"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-led' : args.first).absolute.path;
  Paths.homeOverride = home;
  var round = 0;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;

  srv.listen((req) async {
    await utf8.decoder.bind(req).join();
    round++;
    final frames = <String>[];
    if (round == 1) {
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_w1',
                      'type': 'function',
                      'function': {
                        'name': 'write_chapter',
                        'arguments': jsonEncode({
                          'chapter_id': 'ch002',
                          'mode': 'append',
                          'content': '雨顺着檐角砸下来，把他的肩头砸出一片深色。',
                        }),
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
      // 之后每一轮都是「空 + 无 usage」—— 平台门的另一种形态
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ]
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
  final book = store.get('led') ?? store.create('led');
  final b = store.get(book.id)!;
  if (b.chapters.length < 2) {
    for (var i = b.chapters.length; i < 2; i++) {
      final ch = store.addChapter(book.id, '第 ${i + 1} 章');
      store.writeChapter(book.id, ch.id, '他推开门。' * 40);
    }
  }
  final before = store.readChapter(book.id, 'ch002').length;

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm, registry: reg);

  var finalText = '';
  var cut = '';
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '把 ch002 开头改得更具体',
    modelRef: 'fake/a',
  )) {
    if (e.type == 'tool_result') {
      stdout.writeln('[tool] ${e.payload['name']} → ${'${e.payload['preview']}'.split('\n').first}');
    }
    if (e.type == 'final') {
      finalText = '${e.payload['content']}';
      cut = '${e.payload['cut'] ?? ''}';
    }
  }
  llm.close();
  await srv.close(force: true);

  final after = store.readChapter(book.id, 'ch002').length;
  stdout.writeln('正文变化：$before → $after 字（${after > before ? '已写入 ✓' : '没写入 ✗'}）');
  stdout.writeln('cut=${cut.isEmpty ? '(无)' : cut}');
  stdout.writeln('final 内容 ${finalText.length} 字：');
  stdout.writeln(finalText.split('\n').map((l) => '  $l').join('\n'));

  final ok = after > before && finalText.contains('这一轮改了');
  stdout.writeln(ok ? '\n✓ 通过（活干完了，结论用台账补上）' : '\n✗ 未通过');
  exit(ok ? 0 : 1);
}
