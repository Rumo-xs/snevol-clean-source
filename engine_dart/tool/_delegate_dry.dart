// 临时校验：子代理连着空手时，主代理会不会被挡住、被迫自己想办法。
//
// 假上游按请求特征分流：子代理（system 里带「你负责查资料」）一律返回空内容；
// 主代理连续要求 delegate(researcher)，第三次应当被**挡回**——
// 不再真的发给子代理，而是回一段「自己动手」的可替代做法。
//
// 跑法：dart run tool/_delegate_dry.dart "../.runtime/probe-delegate"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home = Directory(
          args.isEmpty ? '../.runtime/probe-delegate' : args.first)
      .absolute
      .path;
  Paths.homeOverride = home;
  var mainRound = 0;
  var subCalls = 0;

  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  srv.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    var isSub = false;
    try {
      final j = jsonDecode(body) as Map;
      final msgs = (j['messages'] as List).cast<Map>();
      final sys = msgs.isEmpty ? '' : '${msgs.first['content']}';
      isSub = sys.contains('你负责查资料');
    } catch (_) {}

    final frames = <String>[];
    if (isSub) {
      subCalls++;
      // 子代理空手：只有结束帧，没有正文
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ]
          })}\n\n');
    } else {
      mainRound++;
      if (mainRound <= 3) {
        // 连着三次要委派 —— 第三次应当被引擎挡回，不会真的发出去
        frames.add('data: ${jsonEncode({
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'call_d$mainRound',
                        'type': 'function',
                        'function': {
                          'name': 'delegate',
                          'arguments': jsonEncode({
                            'agent': 'researcher',
                            'task': '找一下 ch001 里两个人对话的原文',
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
        frames.add('data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'content': '子代理没用，我自己读完了：ch001 的对话只有两句。'},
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
                'prompt_tokens': 200,
                'completion_tokens': 20,
                'total_tokens': 220
              }
            })}\n\n');
      }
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

  final store = ProjectStore(Paths.projects);
  final book = store.get('dg') ?? store.create('dg');
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  final hints = <String>[];
  var finalText = '';
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '看看 ch001 里两个人说了什么',
    modelRef: 'fake/m',
  )) {
    if (e.type == 'tool_result') {
      final pv = '${e.payload['preview']}';
      if (pv.contains('不再委派')) hints.add(pv);
    }
    if (e.type == 'final') finalText = '${e.payload['content']}';
  }
  llm.close();
  await srv.close(force: true);

  stdout.writeln('\n主代理轮次=$mainRound  子代理实际被调=$subCalls');
  stdout.writeln('挡回提示条数=${hints.length}');
  if (hints.isNotEmpty) {
    stdout.writeln('--- 挡回内容 ---');
    stdout.writeln(hints.first);
  }
  stdout.writeln('\n最终正文=$finalText');
  final ok = subCalls == 2 && hints.isNotEmpty && finalText.isNotEmpty;
  stdout.writeln(ok ? '\n✓ 通过（第三次被挡，主代理自己给出结论）' : '\n✗ 未通过');
  exit(ok ? 0 : 1);
}
