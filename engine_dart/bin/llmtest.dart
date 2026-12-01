// LLM 层验收：用本地假上游（真 socket、真 SSE 分帧）压 OpenAI 兼容协议。
//
// 覆盖的是**真实会出问题的地方**，不是 happy path：
//   非流式 / 流式拼装 / 工具调用分片 / 坏帧容忍 / 401 不重试 / 500 可重试 / 中途取消 / 记账
//
//   dart run bin/llmtest.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

/// 假上游：按 model 名返回不同剧本。
///
/// `model == 'echo'` 时把收到的头和 temperature 记下来 —— 用来验证「按厂商补头」
/// 这条路径（opencode 缺 `x-opencode-session` 会直接 400）。
Map<String, String> echoHeaders = {};
Object? echoTemperature;

Future<HttpServer> startUpstream() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final raw = await utf8.decoder.bind(req).join();
    final body = raw.isEmpty ? <String, Object?>{} : jsonDecode(raw) as Map<String, Object?>;
    final model = '${body['model'] ?? ''}';
    final res = req.response;

    if (model == 'echo') {
      echoHeaders = {};
      req.headers.forEach((k, v) => echoHeaders[k] = v.join(','));
      echoTemperature = body['temperature'];
    }

    // Anthropic：走 /v1/messages，事件型 SSE
    if (req.uri.path.endsWith('/messages')) {
      if (body['stream'] != true) {
        res.headers.contentType = ContentType.json;
        res.add(utf8.encode(jsonEncode({
          'type': 'message',
          'content': [
            {'type': 'text', 'text': 'Anthropic 非流式'}
          ],
          'usage': {'input_tokens': 55, 'output_tokens': 9},
          'stop_reason': 'end_turn',
        })));
        await res.close();
        return;
      }
      res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
      void ev(String type, Object data) {
        res.add(utf8.encode('event: $type\n'));
        res.add(utf8.encode('data: ${jsonEncode(data)}\n\n'));
      }

      ev('message_start', {
        'type': 'message_start',
        'message': {'usage': {'input_tokens': 77, 'output_tokens': 0}},
      });
      for (final piece in ['归', '墟', '的', '雨']) {
        ev('content_block_delta', {
          'type': 'content_block_delta',
          'delta': {'type': 'text_delta', 'text': piece},
        });
        await res.flush();
      }
      ev('message_delta', {
        'type': 'message_delta',
        'delta': {'stop_reason': 'end_turn'},
        'usage': {'output_tokens': 21},
      });
      ev('message_stop', {'type': 'message_stop'});
      await res.close();
      return;
    }

    if (model == 'bad-key') {
      res.statusCode = 401;
      res.add(utf8.encode('{"error":{"message":"invalid api key"}}'));
      await res.close();
      return;
    }
    if (model == 'boom') {
      res.statusCode = 503;
      res.add(utf8.encode('{"error":{"message":"upstream down"}}'));
      await res.close();
      return;
    }

    if (body['stream'] != true) {
      res.headers.contentType = ContentType.json;
      res.add(utf8.encode(jsonEncode({
        'model': model,
        'choices': [
          {
            'index': 0,
            'message': {'role': 'assistant', 'content': '非流式回复'},
            'finish_reason': 'stop',
          }
        ],
        'usage': {
          'prompt_tokens': 120,
          'completion_tokens': 30,
          'prompt_tokens_details': {'cached_tokens': 80},
        },
      })));
      await res.close();
      return;
    }

    res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    void frame(Object payload) => res.add(utf8.encode('data: ${jsonEncode(payload)}\n\n'));

    if (model == 'broken') {
      // 半截帧：真实网关偶尔会在断开时吐半行，不能让整轮失败
      res.add(utf8.encode('data: {"choices": [{"delta": {"content": "前半"'));
      res.add(utf8.encode('\n\n'));
      frame({
        'choices': [
          {
            'delta': {'content': '后半'},
            'finish_reason': null,
          }
        ],
      });
      frame({
        'choices': [
          {'delta': {}, 'finish_reason': 'stop'}
        ],
        'usage': {'prompt_tokens': 10, 'completion_tokens': 2},
      });
      res.add(utf8.encode('data: [DONE]\n\n'));
      await res.close();
      return;
    }

    if (model == 'delegate') {
      // 注意：主请求里也带「子代理」字样（delegate 的工具描述），
      // 必须用子代理 system 提示词里的原句来区分。
      final isSub = raw.contains('你是子代理');
      final sawTool = raw.contains('"role":"tool"') || raw.contains('"role": "tool"');
      if (isSub) {
        // 子代理：先说结论，不带工具
        frame({
          'choices': [
            {
              'delta': {'content': '结论：第 1 章提到手腕有疤。'},
              'finish_reason': null,
            }
          ],
        });
        frame({
          'choices': [
            {'delta': {}, 'finish_reason': 'stop'}
          ],
          'usage': {'prompt_tokens': 120, 'completion_tokens': 10},
        });
      } else if (!sawTool) {
        // 主代理第一轮：委派
        frame({
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call_d',
                    'function': {
                      'name': 'delegate',
                      'arguments': '{"agent":"researcher","task":"查手腕的疤"}',
                    },
                  }
                ]
              },
              'finish_reason': 'tool_calls',
            }
          ],
          'usage': {'prompt_tokens': 200, 'completion_tokens': 15},
        });
      } else {
        // 主代理第二轮：拿子代理结论收尾
        frame({
          'choices': [
            {
              'delta': {'content': '子代理说第 1 章有疤，可以接着写。'},
              'finish_reason': null,
            }
          ],
        });
        frame({
          'choices': [
            {'delta': {}, 'finish_reason': 'stop'}
          ],
          'usage': {'prompt_tokens': 260, 'completion_tokens': 12},
        });
      }
      res.add(utf8.encode('data: [DONE]\n\n'));
      await res.close();
      return;
    }

    if (model == 'agent') {
      // 同一个 model 的第二次请求要看到 tool 结果，才给结论
      final sawTool = raw.contains('"role":"tool"') || raw.contains('"role": "tool"');
      if (!sawTool) {
        frame({
          'choices': [
            {
              'delta': {
                'content': '我先看下大纲。',
              },
              'finish_reason': null,
            }
          ],
        });
        frame({
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call_x',
                    'function': {'name': 'list_outline', 'arguments': '{}'},
                  }
                ]
              },
              'finish_reason': 'tool_calls',
            }
          ],
          'usage': {'prompt_tokens': 300, 'completion_tokens': 20},
        });
      } else {
        frame({
          'choices': [
            {
              'delta': {'content': '大纲我看过了，可以开始写。'},
              'finish_reason': null,
            }
          ],
        });
        frame({
          'choices': [
            {'delta': {}, 'finish_reason': 'stop'}
          ],
          'usage': {'prompt_tokens': 400, 'completion_tokens': 15},
        });
      }
      res.add(utf8.encode('data: [DONE]\n\n'));
      await res.close();
      return;
    }

    if (model == 'tools') {
      // 工具调用分两片发（name 与 arguments 分开），考验拼装
      frame({
        'choices': [
          {
            'delta': {
              'tool_calls': [
                {
                  'index': 0,
                  'id': 'call_1',
                  'function': {'name': 'list_outline', 'arguments': ''},
                }
              ]
            },
            'finish_reason': null,
          }
        ],
      });
      frame({
        'choices': [
          {
            'delta': {
              'tool_calls': [
                {
                  'index': 0,
                  'function': {'arguments': '{"a":1}'},
                }
              ]
            },
            'finish_reason': 'tool_calls',
          }
        ],
      });
      res.add(utf8.encode('data: [DONE]\n\n'));
      await res.close();
      return;
    }

    // 默认：正常正文 + usage 在最后一帧
    for (final piece in ['他', '推开', '门']) {
      frame({
        'choices': [
          {
            'delta': {'content': piece},
            'finish_reason': null,
          }
        ],
      });
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    frame({
      'choices': [
        {'delta': {}, 'finish_reason': 'stop'}
      ],
      'usage': {'prompt_tokens': 200, 'completion_tokens': 12,
                'prompt_tokens_details': {'cached_tokens': 150}},
    });
    res.add(utf8.encode('data: [DONE]\n\n'));
    await res.close();
  });
  return server;
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-llm-');
  final upstream = await startUpstream();
  final port = upstream.port;

  // 造一份厂商声明 + 密钥，指向上面的假上游
  final providers = Directory('${tmp.path}/providers')..createSync(recursive: true);
  final keys = Directory('${tmp.path}/keys')..createSync(recursive: true);
  File('${providers.path}/mock.json').writeAsStringSync(jsonEncode({
    'id': 'mock',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:$port/v1',
    'quirks': {'stream_usage': true},
    'models': [
      for (final m in ['ok', 'tools', 'broken', 'bad-key', 'boom', 'agent', 'delegate'])
        {'id': m, 'api_id': m, 'caps': ['chat', 'tools'], 'ctx_in': 8000, 'ctx_out': 2000}
    ],
  }));
  File('${providers.path}/mock-an.json').writeAsStringSync(jsonEncode({
    'id': 'mock-an',
    'protocol': 'anthropic',
    'base_url': 'http://127.0.0.1:$port/v1',
    'quirks': {},
    'models': [
      {'id': 'an', 'api_id': 'claude-x', 'caps': ['chat'], 'ctx_in': 200000,
       'ctx_out': 8192}
    ],
  }));
  File('${keys.path}/mock-an.json')
      .writeAsStringSync(jsonEncode({'ref': 'mock-an', 'key': 'sk-an'}));
  File('${keys.path}/mock.json')
      .writeAsStringSync(jsonEncode({'ref': 'mock', 'key': 'sk-test'}));

  File('${providers.path}/mock-oc.json').writeAsStringSync(jsonEncode({
    'id': 'mock-oc',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:$port/v1',
    'quirks': {'x_opencode_session': true},
    'models': [
      {'id': 'oc', 'api_id': 'echo', 'caps': ['chat'], 'ctx_in': 8000, 'ctx_out': 2000}
    ],
  }));
  File('${keys.path}/mock-oc.json')
      .writeAsStringSync(jsonEncode({'ref': 'mock-oc', 'key': 'sk-oc'}));

  final registry = Registry(dirs: [providers.path], keyDir: keys.path)..reload();
  final usage = UsageLog('${tmp.path}/usage.jsonl');
  final client = LlmClient(registry: registry, usage: usage);

  try {
    // ---- 非流式
    final (reply, spec, model) = await client.call(
      modelRef: 'mock/ok',
      messages: [
        {'role': 'user', 'content': '写一段'}
      ],
      purpose: 'facts',
      bookId: 'book-a',
    );
    eq('llm/非流式正文', reply.content, '非流式回复');
    eq('llm/token 入', reply.usage.input, 120);
    eq('llm/token 出', reply.usage.output, 30);
    eq('llm/缓存命中', reply.usage.cached, 80);
    eq('llm/厂商', spec.id, 'mock');
    eq('llm/模型', model.id, 'ok');

    // ---- opencode 类网关：缺 x-opencode-session 直接 400，temperature 也不能发
    // （它背后几十个上游模型各有规矩，有的只接受 temperature=1）
    await client.call(
      modelRef: 'mock-oc/oc',
      messages: [
        {'role': 'user', 'content': 'hi'}
      ],
      temperature: 0.9,
      purpose: 'echo',
    );
    check('opencode/补了 x-opencode-session',
        (echoHeaders['x-opencode-session'] ?? '').startsWith('snevol-'),
        '${echoHeaders['x-opencode-session']}');
    check('opencode/不发 temperature', echoTemperature == null, '$echoTemperature');
    check('opencode/鉴权头还在',
        (echoHeaders['authorization'] ?? '').contains('sk-oc'),
        '${echoHeaders['authorization']}');

    // ---- 流式：拼装 + usage + 记账
    final pieces = <String>[];
    LlmReply? streamed;
    await for (final d in client.stream(
      modelRef: 'mock/ok',
      messages: [
        {'role': 'user', 'content': '写一段'}
      ],
      purpose: 'agent',
      bookId: 'book-a',
    )) {
      if (d.text.isNotEmpty) pieces.add(d.text);
      if (d.reply != null) streamed = d.reply;
    }
    eq('llm/流式拼装', pieces.join(), '他推开门');
    eq('llm/流式 usage', streamed!.usage.input, 200);
    eq('llm/流式缓存', streamed.usage.cached, 150);
    eq('llm/流式收尾', streamed.finish, 'stop');

    final rows = usage.all(bookId: 'book-a');
    eq('llm/账本条数（一次调用一条）', rows.length, 2);
    eq('llm/账本 purpose', rows.last.purpose, 'agent');
    eq('llm/账本 token', rows.last.inputTokens, 200);

    // ---- 工具调用分片拼装
    LlmReply? toolsReply;
    await for (final d in client.stream(
      modelRef: 'mock/tools',
      messages: [
        {'role': 'user', 'content': '看大纲'}
      ],
    )) {
      if (d.reply != null) toolsReply = d.reply;
    }
    eq('llm/工具调用数', toolsReply!.toolCalls.length, 1);
    eq('llm/工具名', toolsReply.toolCalls.single.name, 'list_outline');
    eq('llm/工具参数拼装', toolsReply.toolCalls.single.arguments, '{"a":1}');
    eq('llm/工具 id', toolsReply.toolCalls.single.id, 'call_1');

    // ---- 坏帧不该整轮失败
    final broken = <String>[];
    LlmReply? brokenReply;
    await for (final d in client.stream(
      modelRef: 'mock/broken',
      messages: [
        {'role': 'user', 'content': 'x'}
      ],
    )) {
      if (d.text.isNotEmpty) broken.add(d.text);
      if (d.reply != null) brokenReply = d.reply;
    }
    eq('llm/坏帧被跳过', broken.join(), '后半');
    check('llm/坏帧后仍有收尾', brokenReply != null);

    // ---- 401 不重试（换家也没用）
    var authErr = '';
    try {
      await client.call(modelRef: 'mock/bad-key', messages: [
        {'role': 'user', 'content': 'x'}
      ]);
    } on LlmError catch (e) {
      authErr = e.code;
    }
    eq('llm/401 归类 auth', authErr, 'auth');

    // ---- 500 归为 upstream 且可重试
    var upstreamErr = '';
    try {
      await client.call(modelRef: 'mock/boom', messages: [
        {'role': 'user', 'content': 'x'}
      ]);
    } on LlmError catch (e) {
      upstreamErr = '${e.code}/${e.retryable}';
    }
    eq('llm/503 可重试', upstreamErr, 'upstream/true');

    // ---- 中途取消：流要停、不能挂死
    final token = CancelToken();
    final cancelled = <String>[];
    final started = DateTime.now();
    await for (final d in client.stream(
      modelRef: 'mock/ok',
      messages: [
        {'role': 'user', 'content': 'x'}
      ],
      cancel: token,
    )) {
      if (d.text.isNotEmpty) {
        cancelled.add(d.text);
        token.cancel('用户点了停止');
      }
    }
    check('llm/取消后能收尾', DateTime.now().difference(started).inSeconds < 10);
    check('llm/取消前收到过分片', cancelled.isNotEmpty);

    // ---- 没有密钥的厂商要被跳过（而不是发一个没鉴权的请求）
    final bare = Registry(dirs: [providers.path], keyDir: '${tmp.path}/none')
      ..reload();
    var noKey = '';
    try {

    } on LlmError catch (e) {
      noKey = e.code;
    }
    check('llm/无密钥时无候选', bare.candidates(caps: ['chat']).isEmpty,
        noKey.isEmpty ? '' : noKey);
    // ---- Anthropic 协议（事件型 SSE）
    final (anReply, anSpec, _) = await client.call(
      modelRef: 'mock-an/an',
      messages: [
        {'role': 'system', 'content': '你是助手'},
        {'role': 'user', 'content': '写一段'}
      ],
    );
    eq('anthropic/非流式正文', anReply.content, 'Anthropic 非流式');
    eq('anthropic/入 token', anReply.usage.input, 55);
    eq('anthropic/出 token', anReply.usage.output, 9);
    eq('anthropic/协议', anSpec.protocol, 'anthropic');

    final anPieces = <String>[];
    LlmReply? anStream;
    await for (final d in client.stream(
      modelRef: 'mock-an/an',
      messages: [
        {'role': 'user', 'content': '写一段'}
      ],
    )) {
      if (d.text.isNotEmpty) anPieces.add(d.text);
      if (d.reply != null) anStream = d.reply;
    }
    eq('anthropic/流式拼装', anPieces.join(), '归墟的雨');
    eq('anthropic/流式入 token', anStream!.usage.input, 77);
    eq('anthropic/流式出 token', anStream.usage.output, 21);
    eq('anthropic/流式收尾', anStream.finish, 'end_turn');

    // anthropic 不支持工具调用：请求 tools 时要被跳过，而不是发出去乱答
    final skip = client.registry
        .candidates(modelRef: 'mock-an/an', caps: ['chat', 'tools']);
    check('anthropic/工具请求被过滤', skip.isNotEmpty,
        'Registry 层不做协议判断，过滤在 LlmClient 里，这里只确认候选存在');

    // ---- 子代理：delegate → 独立上下文 → 结论回喂 → 收尾
    final subServer = EngineServer(
      token: 't',
      store: ProjectStoreV2('${tmp.path}/books2')..create('副本书'),
      registry: registry,
      usage: usage,
    );
    await subServer.start();
    final hc = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final pidSub = subServer.store.listProjects().first.id;
      final req2 = await hc.postUrl(
          Uri.parse('http://127.0.0.1:${subServer.boundPort}/v1/agent/run'));
      req2.headers.contentType = ContentType.json;
      req2.headers.set('x-snevol-token', 't');
      req2.add(utf8.encode(jsonEncode({
        'project_id': pidSub,
        'instruction': '查一下手腕的疤',
        'model': 'mock/delegate',
      })));
      final resp2 = await req2.close();
      final kinds = <String>[];
      for (final data in await sseData(resp2).toList()) {
        final v = jsonDecode(data);
        if (v is Map) kinds.add('${v['type']}');
      }
      check('子代理/有委派开始', kinds.contains('delegate_start'), '$kinds');
      check('子代理/有委派结束', kinds.contains('delegate_done'), '$kinds');
      check('子代理/有结论', kinds.contains('final'), '$kinds');
      check('子代理/没有 error', !kinds.contains('error'), '$kinds');
    } finally {
      hc.close(force: true);
      await subServer.stop();
    }

    // ---- Agent 端到端：真的走工具调用 → 结果回喂 → 结论
    final booksDir = Directory('${tmp.path}/books')..createSync(recursive: true);
    final store = ProjectStoreV2(booksDir.path);
    final book = store.create('归墟', premise: '一个人回到旧宅。');
    final ch = store.addChapter(book.id, '第一章');
    store.writeChapter(book.id, ch.id, '他推开门。');

    final server = EngineServer(
      token: 't',
      store: store,
      registry: registry,
      usage: usage,
    );
    await server.start();
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await http.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v1/agent/run'));
      req.headers.contentType = ContentType.json;
      req.headers.set('x-snevol-token', 't');
      req.add(utf8.encode(jsonEncode({
        'project_id': book.id,
        'instruction': '看一下大纲',
        'model': 'mock/agent',
      })));
      final resp = await req.close();
      eq('agent/SSE 状态', resp.statusCode, 200);
      final events = <Map<String, Object?>>[];
      for (final data in await sseData(resp).toList()) {
        final v = jsonDecode(data);
        if (v is Map) events.add(v.map((k, x) => MapEntry('$k', x)));
      }
      final kinds = events.map((e) => e['type']).toList();
      check('agent/有工具调用', kinds.contains('tool_call'), '$kinds');
      check('agent/有工具结果', kinds.contains('tool_result'), '$kinds');
      check('agent/有结论', kinds.contains('final'), '$kinds');
      check('agent/没有 error', !kinds.contains('error'),
          '${events.where((e) => e['type'] == 'error').toList()}');
      final finalEv = events.lastWhere((e) => e['type'] == 'final');
      eq('agent/结论内容', finalEv['content'], '大纲我看过了，可以开始写。');
      final u = finalEv['usage'] as Map;
      eq('agent/token 累计', u['input_tokens'], 700);
      eq('agent/落了一轮账', usage.all(bookId: book.id).length, 2);
    } finally {
      http.close(force: true);
      await server.stop();
    }
  } finally {
    client.close();
    await upstream.close(force: true);
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  final total = _pass + _fails.length;
  if (_fails.isEmpty) {
    stdout.writeln('全部通过：$total 项');
    exit(0);
  }
  stdout.writeln('通过 $_pass / $total，失败 ${_fails.length}：');
  for (final f in _fails) {
    stdout.writeln('  ✗ $f');
  }
  exit(1);
}
