// 临时探针：跑一次**真实 Agent 主循环**，只为看落盘的日志长什么样。
//
// 假上游返回一段带半句结尾的长文本（>120 字），于是这一轮应当被判定成
// soft_cut —— 同时验证 stream / cut / done 三类新行都能被 jsonEncode 写下去，
// 以及 `read_agent_run` 能把「哪一章是半截的」说给模型听。
//
// 跑法：dart run tool/_diag_agent.dart "../.runtime/probe-agent"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';
import '../lib/src/tools.dart';

const String _prose = '他伸手把门带上。走廊里只剩下呼吸声，她靠在墙上，抬眼看他。'
    '灯光从她肩头滑下去，落在地板上一小片。她说了一句什么，声音很轻，'
    '他没有听清，只看见她的嘴唇动了一下。他往前走了一步，'
    '她没有退，反而把手里那只杯子放到了旁边的柜子上，'
    '杯底和木面接触的那一声很轻，像是替她把后面那半句话也说完了。'
    '窗外的雨还在下，落在铁皮雨棚上，密得像有人在数数。'
    '她低下头，把额前的头发别到耳后，然后';

Future<void> main(List<String> args) async {
  final home = Directory(args.isEmpty ? '../.runtime/probe-agent' : args.first)
      .absolute
      .path;
  Paths.homeOverride = home;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  srv.listen((req) async {
    req.response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    final payload = jsonEncode({
      'choices': [
        {
          'delta': {'content': _prose},
          'finish_reason': null,
        }
      ],
    });
    final done = jsonEncode({
      'choices': [
        {
          'delta': {},
          'finish_reason': 'stop',
        }
      ],
    });
    req.response.add(utf8.encode('data: $payload\n\ndata: $done\n\ndata: [DONE]\n\n'));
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
  final book = store.get('归墟') ?? store.create('归墟');
  final pid = book.id;
  stdout.writeln('[probe] home=$home pid=$pid');

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(
      registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  await for (final e in agent.run(
    bookId: pid,
    instruction: '看一眼就行，不要改任何东西',
    modelRef: 'fake/m',
  )) {
    if (e.type == 'warning' ||
        e.type == 'error' ||
        e.type == 'final' ||
        e.type == 'context') {
      stdout.writeln('[event] ${e.type} ${jsonEncode(e.payload)}');
    }
  }
  llm.close();
  await srv.close(force: true);

  final runsDir = Directory('${store.root}/$pid/agent/runs');
  final files = runsDir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  final f = files.last;
  stdout.writeln('\n--- ${f.uri.pathSegments.last} ---');
  for (final line in f.readAsLinesSync()) {
    final j = jsonDecode(line) as Map<String, Object?>;
    final t = j['t'];
    // 正文太长，打摘要
    final shown = Map<String, Object?>.from(j);
    for (final k in ['text', 'result']) {
      final v = '${shown[k] ?? ''}';
      if (v.length > 40) shown[k] = '${v.substring(0, 40)}…(${v.length}字)';
    }
    stdout.writeln('[$t] ${jsonEncode(shown)}');
  }

  final t = Tools(store);
  stdout.writeln('\n--- read_agent_run 渲染 ---');
  stdout.writeln(await t.execute(
      pid, 'read_agent_run', {'run_id': f.uri.pathSegments.last.split('.').first}));
}
