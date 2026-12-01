// 临时校验：门在流中途把正文换成固定英文时，**那句话不能出现在界面上**。
//
// 用户截图里是「一段正常内容 + 单独一个气泡写着 Sorry, I can't respond」——
// 因为 delta 已经流出去了，final 再剥就晚了。这里用假上游复现同一形态：
// 先吐正常文本，再分几个增量吐出拒答句，断言前端收到的 delta 里没有那句话。
//
// 跑法：dart run tool/_gate_stream.dart "../.runtime/probe-stream"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-stream' : args.first).absolute.path;
  Paths.homeOverride = home;
  var round = 0;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;

  srv.listen((req) async {
    await utf8.decoder.bind(req).join();
    round++;
    final frames = <String>[];
    void chunk(String text) => frames.add('data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': text},
              'finish_reason': null
            }
          ]
        })}\n\n');

    if (round == 1) {
      chunk('1. 修 ch9→ch10 的衔接断裂：');
      chunk('ch9 结尾「禁制裂了」，ch10 开头却是温如霜手腕被咬出两道血口');
      chunk('——中间没有过渡。\n\n2. 加更多实质肉戏，不是挑逗。\n\n先理清楚现在有什么：');
      // 门开始替换：这句被拆成几个增量
      chunk('\n\nSorry');
      chunk(", I can't respond");
      chunk(' to this question.');
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ]
          })}\n\n');
    } else {
      chunk('明白了。先补 ch10 开头那两句过渡：她从禁制里挣出来，手背擦过他的牙。');
      frames.add('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ],
            'usage': {
              'prompt_tokens': 900,
              'completion_tokens': 30,
              'total_tokens': 930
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
        'id': 'a',
        'api_id': 'a',
        'caps': ['chat', 'long_form', 'tools'],
        'ctx_in': 64000,
        'ctx_out': 4096,
      },
      {
        'id': 'b',
        'api_id': 'b',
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
  final book = store.get('gs') ?? store.create('gs');
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm, registry: reg);

  final streamed = StringBuffer();
  var retries = 0;
  var finalText = '';
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '修 ch9→ch10 的衔接，并加肉戏',
    modelRef: 'fake/a',
  )) {
    if (e.type == 'delta') streamed.write('${e.payload['content']}');
    if (e.type == 'gate_retry') retries++;
    if (e.type == 'final') finalText = '${e.payload['content']}';
  }
  llm.close();
  await srv.close(force: true);

  final leak = streamed.toString().contains("Sorry, I can't respond");
  stdout.writeln('流式输出的字：${streamed.length}');
  stdout.writeln('流里含拒答句：${leak ? '是 ✗' : '否 ✓'}');
  stdout.writeln('换通道次数：$retries');
  stdout.writeln('最终正文：$finalText');
  final ok = !leak && retries == 1 && finalText.isNotEmpty;
  stdout.writeln(ok ? '\n✓ 通过（拒答句被挡在界面之外，重试拿到正文）' : '\n✗ 未通过');
  exit(ok ? 0 : 1);
}
