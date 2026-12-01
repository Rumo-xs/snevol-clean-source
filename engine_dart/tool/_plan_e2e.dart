// 临时校验：`update_plan` 端到端——模型调它、引擎执行、**下一轮把它投影回上下文**。
//
// 假上游第 1 次请求返回一个 update_plan 工具调用，第 2 次返回结论。
// 脚本会把第 2 次请求里那条 tool 回执打出来：模型看不看得见「还剩几步」，
// 全在这一条上。跑法：
//   dart run tool/_plan_e2e.dart "../.runtime/probe-plan"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-plan' : args.first).absolute.path;
  Paths.homeOverride = home;
  var round = 0;
  String? secondRequestTools;

  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;

  srv.listen((req) async {
    // 读请求体：第 2 次要把它里面那条 tool 回执抓出来
    final bodyText = await utf8.decoder.bind(req).join();
    round++;
    if (round == 2) {
      try {
        final j = jsonDecode(bodyText) as Map;
        final msgs = (j['messages'] as List).cast<Map>();
        for (final m in msgs) {
          if (m['role'] == 'tool') {
            secondRequestTools = '${m['content']}';
          }
        }
      } catch (_) {}
    }

    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    final frames = <String>[];
    if (round == 1) {
      final argsJson = jsonEncode({
        'steps': [
          {'text': '确认 ch006 结尾停在哪', 'status': 'done'},
          {'text': '补完最后两段', 'status': 'doing'},
          {'text': '给结论', 'status': 'todo'},
        ]
      });
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_plan_1',
                      'type': 'function',
                      'function': {'name': 'update_plan', 'arguments': argsJson},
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
                'delta': {'content': 'ch006 最后两段补完了，全章 5,219 字。'},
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
    }
    frames.add('data: [DONE]\n\n');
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
    'quirks': {'stream_usage': false},
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'x'}));

  final store = ProjectStore(Paths.projects);
  final book = store.get('planbook') ?? store.create('planbook');
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  String? planResult;
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '把 ch006 最后两段补完',
    modelRef: 'fake/m',
  )) {
    if (e.type == 'tool_call') {
      stdout.writeln('[tool_call] ${e.payload['name']}');
    }
    if (e.type == 'tool_result') {
      planResult = '${e.payload['preview']}';
    }
    if (e.type == 'final') {
      stdout.writeln('[final] ${e.payload['content']}');
    }
  }
  llm.close();
  await srv.close(force: true);

  stdout.writeln('\n--- update_plan 的回执 ---');
  stdout.writeln(planResult ?? '(没有)');
  stdout.writeln('\n--- 第 2 次请求里模型看到的 tool 回执 ---');
  stdout.writeln(secondRequestTools ?? '(没抓到)');

  final runsDir = Directory('${store.root}/${book.id}/agent/runs');
  final files = runsDir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  stdout.writeln('\n--- 运行档案 ---');
  for (final line in files.last.readAsLinesSync()) {
    final j = jsonDecode(line) as Map;
    if (j['t'] == 'plan' || j['t'] == 'done' || j['t'] == 'ledger') {
      final s = jsonEncode(j);
      stdout.writeln('[${j['t']}] ${s.length > 260 ? s.substring(0, 260) : s}');
    }
  }
}
