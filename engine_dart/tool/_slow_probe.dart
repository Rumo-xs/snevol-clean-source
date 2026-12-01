// 探针：**「委派写作器之后一片空白」到底是模型慢，还是进度被堵住**。
//
// 假上游的时序完全可控：
//   主代理      → 立刻回 tool_calls(write_chapter, brief)
//   craft.beat  → 收到后静默 20s 才吐第一个 chunk（模拟「模型在思考」）
//   craft.polish→ 收到后静默 8s
//
// 如果 draftByBeats 里那个 15s 心跳（「已等待 15s」）能按时到界面，
// 它应该出现在 t≈15s；如果被堵住，它会和第一个正文分片一起在 t≈20s 挤出。
//
// 跑法：
//   cd engine_dart
//   SNEVOL_PROMPTS_DIR=.../engine_dart/prompts/zh dart run tool/_slow_probe.dart ../.runtime/probe-slow
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

final t0 = DateTime.now();

String stamp() {
  final ms = DateTime.now().difference(t0).inMilliseconds;
  return '${(ms / 1000).toStringAsFixed(1)}s';
}

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-slow' : args.first).absolute.path;
  Paths.homeOverride = home;
  Directory(home).createSync(recursive: true);
  File(joinPath([home, 'prefs.json'])).writeAsStringSync(jsonEncode({
    'agents': {'drafter': 'fake/dm'},
  }));

  var mainRounds = 0;
  var beatCalls = 0;
  var polishCalls = 0;

  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  srv.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    var sys = '';
    try {
      final j = jsonDecode(body) as Map;
      final msgs = (j['messages'] as List).cast<Map>();
      sys = msgs.isEmpty ? '' : '${msgs.first['content']}';
    } catch (_) {}

    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');

    void chunk(String text) {
      req.response.add(utf8.encode(
          'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {'content': text},
                    'finish_reason': null
                  }
                ]
              })}\n\n'));
    }

    if (sys.contains('代笔人')) {
      // ---- craft.beat：静默 20s，让 15s 心跳有机会被触发 ----
      beatCalls++;
      stdout.writeln('${stamp()}  [上游] craft.beat #$beatCalls 收到，开始静默 20s');
      await Future.delayed(const Duration(seconds: 20));
      stdout.writeln('${stamp()}  [上游] craft.beat #$beatCalls 吐第一个 chunk');
      for (var i = 0; i < 12; i++) {
        chunk('他推开门，屋里没有人。桌上那盏灯还亮着，灯芯短了一截。'
            '他把手放在桌沿上，木头是凉的。窗外有人在倒水，哗的一声，'
            '又静下来。他数到第七下，才听见自己的呼吸。');
        await Future.delayed(const Duration(milliseconds: 120));
      }
      chunk('');
      req.response.add(utf8.encode(
          'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {},
                    'finish_reason': 'stop'
                  }
                ],
                'usage': {'prompt_tokens': 3000, 'completion_tokens': 1200}
              })}\n\n'
              'data: [DONE]\n\n'));
      await req.response.close();
      return;
    }

    if (sys.contains('文字编辑')) {
      // ---- craft.polish：静默 8s ----
      polishCalls++;
      stdout.writeln('${stamp()}  [上游] craft.polish #$polishCalls 收到，开始静默 8s');
      await Future.delayed(const Duration(seconds: 8));
      chunk('他推开门。屋里没人，桌上的灯还亮着，灯芯短了一截。'
          '他手搭在桌沿，木头冰凉。窗外有人倒水，哗一声，又静了。'
          '他数到第七下，才听见自己呼吸。\n\n' * 8);
      chunk('');
      req.response.add(utf8.encode(
          'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {},
                    'finish_reason': 'stop'
                  }
                ],
                'usage': {'prompt_tokens': 3000, 'completion_tokens': 1200}
              })}\n\n'
              'data: [DONE]\n\n'));
      await req.response.close();
      return;
    }

    // ---- 主代理：一次 write_chapter，只给 brief ----
    mainRounds++;
    stdout.writeln('${stamp()}  [上游] 主代理第 $mainRounds 轮');
    if (mainRounds == 1) {
      req.response.add(utf8.encode(
          'data: ${jsonEncode({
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
                              'chapter_id': 'ch001',
                              'brief': '写一段他回到旧屋、发现没人，大约 3200 字。',
                            }),
                          },
                        }
                      ]
                    },
                    'finish_reason': null
                  }
                ]
              })}\n\n'
              'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {},
                    'finish_reason': 'tool_calls'
                  }
                ]
              })}\n\n'
              'data: [DONE]\n\n'));
    } else {
      chunk('写完了。');
      req.response.add(utf8.encode(
          'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {},
                    'finish_reason': 'stop'
                  }
                ]
              })}\n\n'
              'data: [DONE]\n\n'));
    }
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
      },
      {
        'id': 'dm',
        'api_id': 'dm',
        'caps': ['chat', 'long_form', 'tools'],
        'ctx_in': 64000,
        'ctx_out': 4096,
      },
    ],
    'auth': {'key_ref': 'FAKE_API_KEY'},
    'quirks': {'stream_usage': true},
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'x'}));

  final store = ProjectStore(Paths.projects);
  var book = store.get('sp') ?? store.create('sp');
  if (book.chapters.isEmpty) {
    store.addChapter(book.id, '第一章');
    book = store.get('sp')!;
  }
  stdout.writeln('book=${book.id} chapters=${book.chapters.map((c) => c.id).join(",")}');

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  var deltaChars = 0;
  var firstNote = -1.0;
  var firstDelta = -1.0;
  final notes = <String>[];

  await for (final e in agent.run(
    bookId: book.id,
    instruction: '写第一章，3200 字。',
    modelRef: 'fake/m',
  )) {
    final at = DateTime.now().difference(t0).inMilliseconds / 1000.0;
    switch (e.type) {
      case 'sub_note':
        notes.add('${at.toStringAsFixed(1)}s  ${e.payload['content']}');
        if (firstNote < 0) firstNote = at;
        break;
      case 'sub_delta':
        deltaChars += '${e.payload['content']}'.length;
        if (firstDelta < 0) {
          firstDelta = at;
          stdout.writeln('${stamp()}  [引擎] 第一个 sub_delta（$deltaChars 字）');
        }
        break;
      case 'delegate_start':
        stdout.writeln('${stamp()}  [引擎] delegate_start');
        break;
      case 'delegate_done':
        stdout.writeln('${stamp()}  [引擎] delegate_done chars=${e.payload['chars']}');
        break;
    }
  }
  llm.close();
  await srv.close(force: true);

  stdout.writeln('\n--- sub_note 到达时刻（相对 t0）---');
  for (final n in notes) {
    stdout.writeln(n);
  }
  stdout.writeln('\n第一条 sub_note = ${firstNote}s   第一条 sub_delta = ${firstDelta}s');
  stdout.writeln('正文分片共 $deltaChars 字');
  // 判据：15s 心跳若按时到达，第一条 sub_note 必须远早于第一个正文分片。
  final ok = firstNote >= 0 && firstDelta >= 0 && firstDelta - firstNote > 10;
  stdout.writeln(ok
      ? '\n✓ 进度按时到达（提示没有被堵）'
      : '\n✗ 进度被堵：提示与正文分片同时到达');
  exit(ok ? 0 : 1);
}

/// 与 agent.dart 一致的最小路径拼接，避免额外依赖。
String joinPath(List<String> parts) => parts.join(Platform.pathSeparator);
