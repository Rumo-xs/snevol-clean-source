// opencode 厂商支持的自检脚本（可反复跑）。
//
//   dart run tool/opencode_smoke.dart            # 离线：只验头，不打外网
//   dart run tool/opencode_smoke.dart --live     # 追加一次真实调用（读 OPENCODE_API_KEY）
//
// 为什么要有它：opencode 的两个头（`x-opencode-session`、`User-Agent`）都是
// **缺了才报错、补错了不报错**的东西 —— 会话头退化成一个常量、UA 退化成
// `Dart/x.y (dart:io)`，功能照样通，但路由缓存和风控口径就悄悄错了。
// 所以这里用一个假上游把「实际发出去的字节」抓出来断言，而不是靠肉眼。
//
// 运行态隔离：SNEVOL_HOME 指到 .runtime/opencode-smoke，不碰真实账本与密钥。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';

int _failed = 0;

void check(String name, bool ok, [String detail = '']) {
  stdout.writeln('${ok ? '  ✅' : '  ❌'} $name${detail.isEmpty ? '' : '  ← $detail'}');
  if (!ok) _failed++;
}

Future<void> main(List<String> argv) async {
  final live = argv.contains('--live');
  // 固定落到仓库根的 .runtime/opencode-smoke：`dart run` 的 cwd 可能是
  // engine_dart 也可能是根目录，靠 cwd 切会把产物扔得满处都是。
  final repoRoot = File(Platform.script.toFilePath()).parent.parent.parent.path;
  final home = Directory('$repoRoot/.runtime/opencode-smoke').absolute.path;
  Paths.homeOverride = home;
  // 脚本在 tool/ 下时 `Paths.engineRoot` 会算成 tool/../engine（不存在），
  // 于是内置厂商一个都读不到 —— 显式指到真正的 engine/。
  Paths.assetsRoot = '$repoRoot/engine';
  Directory('$home/providers').createSync(recursive: true);
  Directory('$home/data/config/key').createSync(recursive: true);
  stdout.writeln('[smoke] home=$home live=$live');

  // ---------------------------------------------------------------- A. 假上游
  final seen = <Map<String, String>>[];
  final bodies = <Map<String, dynamic>>[];
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  srv.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    try {
      bodies.add((jsonDecode(body) as Map).cast<String, dynamic>());
    } catch (_) {
      bodies.add(<String, dynamic>{});
    }
    seen.add({
      'ua': req.headers.value('user-agent') ?? '',
      'session': req.headers.value('x-opencode-session') ?? '',
      'auth': req.headers.value('authorization') ?? '',
    });
    final wantsStream = body.contains('"stream":true');
    final res = req.response;
    if (wantsStream) {
      res.headers.set('content-type', 'text/event-stream');
      res.write('data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'pong'},
                'finish_reason': null
              }
            ]
          })}\n\n');
      res.write('data: ${jsonEncode({
            'choices': [
              {
                'delta': {},
                'finish_reason': 'stop'
              }
            ]
          })}\n\n');
      res.write('data: [DONE]\n\n');
    } else {
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'pong'},
            'finish_reason': 'stop'
          }
        ],
        'usage': {'prompt_tokens': 3, 'completion_tokens': 1, 'total_tokens': 4},
      }));
    }
    await res.close();
  });

  File('$home/providers/fakeoc.json').writeAsStringSync(jsonEncode({
    'id': 'fakeoc',
    'label': '假 opencode（自检用）',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:${srv.port}/v1',
    'auth': {'type': 'bearer', 'key_ref': 'FAKEOC_API_KEY'},
    'models': [
      {
        'id': 'echo',
        'api_id': 'echo',
        'ctx_in': 8000,
        'ctx_out': 2000,
        'caps': ['chat'],
      }
    ],
    // 主机名不是 opencode.ai，靠这个开关打开同一条代码路径
    'quirks': {'x_opencode_session': true},
  }));
  File('$home/data/config/key/FAKEOC_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKEOC_API_KEY', 'key': 'smoke-key'}));

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));

  stdout.writeln('\n[A] 离线：头是否正确');
  Future<void> call(String bookId, String purpose) => llm.call(
        modelRef: 'fakeoc/echo',
        messages: [
          {'role': 'user', 'content': 'ping'}
        ],
        purpose: purpose,
        bookId: bookId,
      );

  await call('6', 'smoke.a');
  await call('6', 'smoke.b');
  await call('7', 'smoke.a');

  final a = seen[0], b = seen[1], c = seen[2];
  check('带 User-Agent 且不是 Dart 默认值',
      a['ua']!.isNotEmpty && !a['ua']!.startsWith('Dart/'), a['ua']!);
  check('带 x-opencode-session', a['session']!.isNotEmpty);
  check('会话是 UUID 形态',
      RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
          .hasMatch(a['session']!),
      a['session']!);
  check('同一本书两次调用复用同一个会话', a['session'] == b['session'],
      '${a['session']} vs ${b['session']}');
  check('不同书用不同会话', a['session'] != c['session'],
      '${a['session']} vs ${c['session']}');
  check('密钥走 Bearer', a['auth'] == 'Bearer smoke-key', a['auth']!);

  // 流式也走同一条头注入路径 —— 单独验一次，别只测非流式
  var streamText = '';
  var finish = '';
  await for (final d in llm.stream(
    modelRef: 'fakeoc/echo',
    messages: [
      {'role': 'user', 'content': 'ping'}
    ],
    purpose: 'smoke.stream',
    bookId: '6',
  )) {
    streamText += d.text;
    if (d.reply != null) finish = d.reply!.finish;
  }
  check('流式调用能收尾', streamText == 'pong' && finish == 'stop',
      'text=$streamText finish=$finish');
  check('流式与非流式共用同一会话', seen.last['session'] == a['session']);

  // gpt-5.6-luna / gpt-6-luna 把 max_tokens 映射成 max_output_tokens，最小 16：
  // 探测原来发 8 → 400 integer_below_min_value。这里钉住下限，别再退化。
  await llm.call(
    modelRef: 'fakeoc/echo',
    messages: [
      {'role': 'user', 'content': 'ping'}
    ],
    maxTokens: 8,
    purpose: 'smoke.floor',
    bookId: '6',
  );
  final sentMax = (bodies.last['max_tokens'] as num?)?.toInt() ?? 0;
  check('max_tokens 有 16 的下限（请求 8 时实际发 16）', sentMax == 16, 'sent=$sentMax');

  srv.close(force: true);
  llm.close();

  // ---------------------------------------------------------------- B. 真实调用
  if (live) {
    stdout.writeln('\n[B] 联网：真打 opencode');
    // 密钥只从**外部凭据文件**读，和界面里「编辑 → 密钥」保存的那条路径完全一样：
    //   <home>/data/config/key/OPENCODE_API_KEY.json  {ref, key, updated_at}
    // 不走环境变量、不复制副本 —— 一个 ref 一个文件，坏了只坏自己，也方便单独备份。
    final keyDir = '$repoRoot/.runtime/data/config/key';
    final real = File('$keyDir/OPENCODE_API_KEY.json');
    check('密钥在外部文件里（不是环境变量）', real.existsSync(), real.path);
    if (real.existsSync()) {
      final reg2 = Registry(
        dirs: [...Paths.userProviderDirs.reversed],
        keyDir: keyDir,
        // 显式传空 —— 表示这条链路上没有"从环境变量兜底"这回事
        env: const <String, String>{},
      )..reload();
      final llm2 =
          LlmClient(registry: reg2, usage: UsageLog('${Paths.data}/usage.jsonl'));
      final watch = Stopwatch()..start();
      try {
        final (reply, spec, model) = await llm2.call(
          modelRef: 'opencode/gemini-4-argon',
          messages: [
            {'role': 'user', 'content': '只回两个字：收到'}
          ],
          maxTokens: 16,
          purpose: 'smoke.live',
          bookId: '6',
        );
        check('非流式返回正文', reply.content.trim().isNotEmpty, reply.content.trim());
        check('上游是 opencode', spec.id == 'opencode' && model.id == 'gemini-4-argon',
            '${spec.id}/${model.id}');
        stdout.writeln('     finish=${reply.finish} ms=${watch.elapsedMilliseconds} '
            'in=${reply.usage.input} out=${reply.usage.output}');
      } catch (e) {
        check('非流式调用', false, '$e');
      }

      var text = '';
      String? fin;
      try {
        await for (final d in llm2.stream(
          modelRef: 'opencode/gemini-4-argon',
          messages: [
            {'role': 'user', 'content': '只回两个字：收到'}
          ],
          maxTokens: 16,
          purpose: 'smoke.live.stream',
          bookId: '6',
        )) {
          text += d.text;
          if (d.reply != null) fin = d.reply!.finish;
          if (d.error != null) throw d.error!;
        }
        check('流式返回正文且收尾', text.trim().isNotEmpty && fin != null,
            'text=${text.trim()} finish=$fin');
      } catch (e) {
        check('流式调用', false, '$e');
      }
      llm2.close();
    }
  }

  stdout.writeln('\n${_failed == 0 ? 'ALL PASS' : '$_failed 项失败'}');
  exit(_failed == 0 ? 0 : 1);
}
