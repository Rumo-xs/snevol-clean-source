// 改写链路的**端到端**验收：真 socket、真 SSE 分帧、真 Agent 循环。
//
//   dart run bin/writeflow_e2e.dart
//
// 为什么不只做单测：单测只能证明「函数判得对」，证明不了「Agent 真的按这个
// 判据走」。2026-11-14 那次烧掉 70k 字废稿，起因就是委派分支的**接线**，
// 不是某个函数算错 —— 所以这里用假上游把一个模型的「错误动作」演出来，
// 看 Agent 会不会自己挡住。
//
// 三个剧本，各自对应一条改动：
//   A 模型自己写整章 replace → 必须**不落库**，并把「改用 patch/brief」回给它
//   B 模型用 patch 改一句    → 必须**直接落库**，且**不惊动写作模型**
//   C 模型只给 brief         → 必须**交给写作模型**出稿（这条路径不能被打断）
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

String _short(Object? v) {
  final s = '$v'.replaceAll('\n', '⏎');
  return s.length <= 120 ? s : '${s.substring(0, 120)}…';
}

/// 这次请求里**最后一条 user 消息**的正文 —— 工作单就拼在这里。
String _userTextOf(Map<String, Object?> body) {
  final msgs = (body['messages'] as List?) ?? const [];
  var last = '';
  for (final m in msgs) {
    if (m is Map && '${m['role']}' == 'user') last = '${m['content']}';
  }
  return last;
}

/// 剧本：每轮返回一段固定内容。`turn` 从 0 开始。
typedef Script = Map<String, Object?> Function(int turn);

/// 假上游。真 SSE 分帧，形状与 openai 兼容网关一致。
class Upstream {
  Upstream(this.server, this.hits, this.bodies);

  final HttpServer server;
  /// 收到过哪些 model 的请求（用来断言「有没有惊动写作模型」）
  final List<String> hits;
  /// 每次请求的完整 body。用来断言「发出去的用户消息长什么样」——
  /// 工作单是在拼 messages 时塞进去的，只有拦住请求才验得到。
  final List<Map<String, Object?>> bodies;

  String get base => 'http://127.0.0.1:${server.port}/v1';

  static Future<Upstream> start(
    Map<String, Script> scripts, {
    /// 流式增量分几段吐（分片解析也要过一遍）
    int chunks = 3,
  }) async {
    final hits = <String>[];
    final bodies = <Map<String, Object?>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final counters = <String, int>{};
    server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      final body = raw.isEmpty ? <String, Object?>{} : jsonDecode(raw) as Map<String, Object?>;
      final model = '${body['model'] ?? ''}';
      hits.add(model);
      bodies.add(body);
      final n = counters[model] ?? 0;
      counters[model] = n + 1;
      final script = scripts[model];
      final msg = script == null ? {'content': '（没有为 $model 准备剧本）'} : script(n);

      final res = req.response;
      res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
      void sse(Map<String, Object?> j) => res.write('data: ${jsonEncode(j)}\n\n');

      final content = '${msg['content'] ?? ''}';
      final calls = (msg['tool_calls'] as List?) ?? const [];
      final pieces = content.isEmpty ? <String>[] : _split(content, chunks);
      for (final p in pieces) {
        sse({
          'choices': [
            {
              'index': 0,
              'delta': {'content': p},
              'finish_reason': null,
            }
          ],
        });
      }
      for (var i = 0; i < calls.length; i++) {
        final c = calls[i] as Map;
        final fn = (c['function'] as Map);
        sse({
          'choices': [
            {
              'index': 0,
              'delta': {
                'tool_calls': [
                  {
                    'index': i,
                    'id': 'call_${hits.length}_$i',
                    'type': 'function',
                    'function': {
                      'name': fn['name'],
                      'arguments': fn['arguments'],
                    },
                  }
                ],
              },
            }
          ],
        });
      }
      sse({
        'choices': [
          {'index': 0, 'delta': {}, 'finish_reason': calls.isEmpty ? 'stop' : 'tool_calls'}
        ],
        'usage': {'prompt_tokens': 100, 'completion_tokens': 20, 'total_tokens': 120},
      });
      res.write('data: [DONE]\n\n');
      await res.close();
    });
    return Upstream(server, hits, bodies);
  }

  static List<String> _split(String s, int n) {
    if (n <= 1 || s.length <= 1) return [s];
    final step = (s.length / n).ceil();
    return [
      for (var i = 0; i < s.length; i += step) s.substring(i, (i + step).clamp(0, s.length))
    ];
  }
}

Map<String, Object?> chapterText(int paras, {int tag = 0, String body = '他把窗推开，雨声一下子涌进来。'}) {
  final sb = StringBuffer();
  for (var i = 0; i < paras; i++) {
    sb.writeln('第${i + 1}段：$body');
  }
  sb.write('（第 $tag 号）');
  return {'text': sb.toString()};
}

String readChapter(ProjectStoreV2 store, String pid, String cid) => store.readChapter(pid, cid);

Future<void> main() async {
  final home = Directory.systemTemp.createTempSync('snevol-e2e-home-');
  final projects = Directory.systemTemp.createTempSync('snevol-e2e-proj-');
  // 写作模型必须在 prefs 里配好，`_drafterRef()` 才认——不配就等于没开委派，
  // 剧本 A/B/C 会全部走错分支，验收就没意义了。
  Paths.homeOverride = home.path;
  File('${home.path}/prefs.json').writeAsStringSync(
      jsonEncode({'agents': {'drafter': 'fake/drafter-model'}}));
  final store = ProjectStoreV2(projects.path);
  final book = store.create('E2E 验收书', premise: '雨夜。');
  final pid = book.id;
  final cid = store.addChapter(pid, '第一章 雨夜').id;
  final src = chapterText(80, tag: 1)['text'] as String;
  store.writeChapter(pid, cid, src);

  try {
    await _scenarios(store, pid, cid, src, home);
  } finally {
    try {
      home.deleteSync(recursive: true);
      projects.deleteSync(recursive: true);
    } catch (_) {}
  }

  stdout.writeln('通过 $_pass 例');
  if (_fails.isNotEmpty) {
    stdout.writeln('失败 ${_fails.length} 例：');
    for (final f in _fails) {
      stdout.writeln('  ✗ $f');
    }
    exit(1);
  }
  stdout.writeln('全部通过');
}

Future<void> _scenarios(
  ProjectStoreV2 store,
  String pid,
  String cid,
  String src,
  Directory home,
) async {
  // home 用来临时关掉 / 还原「正文写作模型」配置，见剧本 D
  // ── A：模型自己写整章 replace → 必须不落库 ──
  {
    final long = '改' * 2000; // 远低于原章 60%，同时也够长以触发「别自己写」
    var up = await Upstream.start({
      'fake/main-model': (t) => t == 0
          ? {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'write_chapter',
                    'arguments': jsonEncode({
                      'chapter_id': cid,
                      'mode': 'replace',
                      'content': long,
                    }),
                  }
                }
              ],
            }
          : {'content': '收到，改用 patch。'},
      'fake/drafter-model': (t) => {'content': '（不该被调用）'},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      final res = await _run(agent, pid, cid, '把第 1 段改一下');
      check('A/章节没有被覆盖', readChapter(store, pid, cid) == src,
          '${readChapter(store, pid, cid).length} vs ${src.length}');
      check('A/没有惊动写作模型', !up.hits.contains('fake/drafter-model'), '${up.hits}');
      final guard = res.toolResults.join('\n');
      check('A/把「改用 patch/brief」回给了模型',
          guard.contains('已拦下') && guard.contains('mode=patch'), _short(guard));
      check('A/说明白了多少字白花', guard.contains('2000 字'), _short(guard));
    } finally {
      await up.server.close(force: true);
    }
  }

  // ── B：patch 改一句 → 直接落库，不委派 ──
  {
    var up = await Upstream.start({
      'fake/main-model': (t) => t == 0
          ? {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'write_chapter',
                    'arguments': jsonEncode({
                      'chapter_id': cid,
                      'mode': 'patch',
                      'old': '第1段：他把窗推开',
                      'new': '第1段：他一把推开窗',
                    }),
                  }
                }
              ],
            }
          : {'content': '改好了。'},
      'fake/drafter-model': (t) => {'content': '（不该被调用）'},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      final res = await _run(agent, pid, cid, '把第 1 段那句改成「一把推开窗」');
      final after = readChapter(store, pid, cid);
      check('B/patch 生效', after.contains('第1段：他一把推开窗'), _short(after));
      check('B/其余一字未动', after.length == src.length + 1, '${after.length} vs ${src.length + 1}');
      check('B/没有惊动写作模型', !up.hits.contains('fake/drafter-model'), '${up.hits}');
      final rec = res.toolResults.join('\n');
      check('B/回执带改动处上下文', rec.contains('改动处：'), _short(rec));
    } finally {
      await up.server.close(force: true);
    }
  }

  // ── D：连续整章覆盖 4 次 → 第 4 次被台账拦下 ──
  //
  // 实测原型：ch043 被整章覆盖 6 次，一章占 24 轮。台账的意义就是让这种
  // 「重掷第 4 版」根本发生不了。
  {
    final pid = ps2(store, '台账书');
    final cid = store.addChapter(pid, '第一章').id;
    final base = chapterText(80, tag: 20)['text'] as String;
    store.writeChapter(pid, cid, base);
    final versions = [for (var i = 1; i <= 4; i++) chapterText(80, tag: 20 + i)['text'] as String];
    // 这条剧本验的是**台账**，所以先关掉写作模型：配了 drafter 时
    // writeReplaceWaste 会在更前面把「自己写整章」拦下，台账根本轮不到。
    final prefsFile = File('${home.path}/prefs.json');
    final savedPrefs = prefsFile.readAsStringSync();
    prefsFile.writeAsStringSync('{}');
    var up = await Upstream.start({
      'fake/main-model': (t) => t < 4
          ? {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'write_chapter',
                    'arguments': jsonEncode({
                      'chapter_id': cid,
                      'mode': 'replace',
                      'content': versions[t],
                    }),
                  }
                }
              ],
            }
          : {'content': '第四版被拦，我改用 patch。'},
      'fake/drafter-model': (t) => {'content': '（不该被调用）'},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      final res = await _run(agent, pid, cid, '这一章重写几遍直到满意');
      final after = store.readChapter(pid, cid);
      check('D/前 3 次覆盖落库', after == versions[2], '${after.length} 字');
      check('D/第 4 次没有落库', after != versions[3] && !after.contains('第 24 号'),
          '${after.length} 字');
      final blocked = res.toolResults.where((r) => r.contains('整章覆盖')).toList();
      check('D/拦下时讲清了次数', blocked.isNotEmpty && blocked.first.contains('3 次'),
          blocked.isEmpty ? '（没有拦截文案）' : blocked.first);
      check('D/拦下时指向 patch', blocked.isNotEmpty && blocked.first.contains('mode=patch'),
          blocked.isEmpty ? '（没有拦截文案）' : blocked.first);
      check('D/没有惊动写作模型', !up.hits.contains('fake/drafter-model'), '${up.hits}');
    } finally {
      prefsFile.writeAsStringSync(savedPrefs);
      await up.server.close(force: true);
    }
  }

  // ── E：同一段读两遍 → 第二次不重发正文 ──
  {
    final pid = ps2(store, '重读书');
    final cid = store.addChapter(pid, '第一章').id;
    store.writeChapter(pid, cid, chapterText(80, tag: 30)['text'] as String);
    var up = await Upstream.start({
      'fake/main-model': (t) => t < 2
          ? {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'read_chapter',
                    'arguments': jsonEncode({'chapter_id': cid, 'offset': 0}),
                  }
                }
              ],
            }
          : {'content': '读过了，不改。'},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      final res = await _run(agent, pid, cid, '把这一章读一遍看看');
      final reads = res.toolResults.where((r) => r.contains('ch001')).toList();
      check('E/两次读都发给了模型', reads.length >= 2, '${reads.length} / ${res.toolResults.length}');
      final second = reads.length >= 2 ? reads[1] : '';
      check('E/第二次不重发正文', !second.contains('第80段：'), _short(second));
      check('E/第二次说明正文没变', second.contains('已经读过'), _short(second));
    } finally {
      await up.server.close(force: true);
    }
  }

  // ── C：只给 brief → 必须交给写作模型 ──
  {
    final drafted = '南依柠把伞合上，水顺着伞骨滴到脚背。\n\n她没说话，先把外套脱了。';
    var up = await Upstream.start({
      'fake/main-model': (t) => t == 0
          ? {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'write_chapter',
                    'arguments': jsonEncode({
                      'chapter_id': cid,
                      'brief': '她进门，脱外套，不说话。约 40 字。',
                    }),
                  }
                }
              ],
            }
          : {'content': '写好了。'},
      'fake/drafter-model': (t) => {'content': drafted},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      await _run(agent, pid, cid, '接着写一段');
      check('C/写作模型被调用', up.hits.contains('fake/drafter-model'), '${up.hits}');
      final after = readChapter(store, pid, cid);
      check('C/正文来自写作模型', after.contains('南依柠把伞合上'), _short(after));
      check('C/是追加不是覆盖', after.length > src.length, '${after.length} vs ${src.length}');
      // 反向断言：指令里没点章号，就一个字都不加 —— 不猜「他大概想改哪几章」
      check('C/没点章号时不出工作单',
          !_userTextOf(up.bodies.first).contains('【工作单】'),
          _short(_userTextOf(up.bodies.first)));
    } finally {
      await up.server.close(force: true);
    }
  }

  // ── F：连着读 3 次、一个字没写 → 第 3 次的结果里必须有提醒 ──
  //
  // 实测轮 54–58 连着 read_chapter 四次才动笔，轮 60–61 又连读两次。
  // 每一轮都要背一整套上下文，产出的信息是 0 —— 96 次调用里有 22 次是这样。
  {
    final pid = ps2(store, '打转书');
    final cid = store.addChapter(pid, '第一章').id;
    // 要够长，三页 offset 才读得到不同的正文（否则 2、3 页是空串）
    store.writeChapter(pid, cid, chapterText(400, tag: 40)['text'] as String);
    var up = await Upstream.start({
      'fake/main-model': (t) => t < 3
          ? {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'read_chapter',
                    'arguments': jsonEncode({
                      'chapter_id': cid,
                      'offset': t * 3600,
                    }),
                  }
                }
              ],
            }
          : {'content': '不读了，直接说结论。'},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      final res = await _run(agent, pid, cid, '把这一章从头到尾看一遍');
      // 三页 offset 都不同，正文片段也不同 —— 只能按章节 id 认这三条回执
      final reads = res.toolResults.where((r) => r.contains(cid)).toList();
      check('F/三次读都发给了模型', reads.length >= 3, '${reads.length}');
      if (reads.length >= 3) {
        check('F/第 1 次不提醒', !reads[0].contains('连着第'), _short(reads[0]));
        check('F/第 2 次不提醒（翻页是正常的）', !reads[1].contains('连着第'),
            _short(reads[1]));
        check('F/第 3 次提醒在打转', reads[2].contains('连着第 3 次读'), _short(reads[2]));
        check('F/提醒点明缺的是决定', reads[2].contains('缺的不是材料，是决定'),
            _short(reads[2]));
        check('F/提醒只加话、不吞正文', reads[2].contains('段：'), _short(reads[2]));
      }
    } finally {
      await up.server.close(force: true);
    }
  }

  // ── G：指令点了两章 → 第一条 user 消息里必须有工作单 ──
  //
  // 67 轮里最致命的一句缺失是「两章里还剩一章没动」。这句话要有主语，
  // 主语只能从指令里认出来；认不出来就一个字都不加（见 C 的断言）。
  {
    final pid = ps2(store, '工作单书');
    final c1 = store.addChapter(pid, '第一章').id;
    final c2 = store.addChapter(pid, '第二章').id;
    store.writeChapter(pid, c1, chapterText(30, tag: 50)['text'] as String);
    store.writeChapter(pid, c2, chapterText(30, tag: 51)['text'] as String);
    var up = await Upstream.start({
      'fake/main-model': (t) => {'content': '好，我按工作单来。'},
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      await _run(agent, pid, c1, '第1章和第2章各加一句环境描写');
      final first = up.bodies.isEmpty ? <String, Object?>{} : up.bodies.first;
      final u = _userTextOf(first);
      check('G/工作单进了 user 消息', u.contains('【工作单】'), _short(u));
      check('G/工作单点明章数', u.contains('涉及 2 章'), _short(u));
      check('G/工作单给出顺序', u.contains('$c1 → $c2'), _short(u));
      check('G/工作单排在任务前面', u.indexOf('【工作单】') < u.indexOf('【这次要做的】'),
          '${u.indexOf('【工作单】')} vs ${u.indexOf('【这次要做的】')}');
      check('G/工作单没吃掉原指令', u.contains('各加一句环境描写'), _short(u));
    } finally {
      await up.server.close(force: true);
    }
  }

  // ── H：连着读 8 次一个字没写 → 直接停下，不许继续烧 ──
  //
  // 提醒（3 次）是软的，这条是硬的。没有它，一个「只读不写」的死循环会一路
  // 跑到 200 步上限 —— 每一步都要重发一整套上下文，账单一分不少。
  {
    final pid = ps2(store, '空转书');
    final cid = store.addChapter(pid, '第一章').id;
    // 8 页 offset 都要读得到正文（8 × 3600 字）
    store.writeChapter(pid, cid, chapterText(2000, tag: 60)['text'] as String);
    var up = await Upstream.start({
      'fake/main-model': (t) => t > 20
          // 保险丝失效时别真跑到 200 步 —— 让断言去失败，不要耗 20 分钟
          ? {'content': '（兜底：停）'}
          : {
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'read_chapter',
                    'arguments': jsonEncode({
                      'chapter_id': cid,
                      'offset': t * 3600,
                    }),
                  }
                }
              ],
            },
    });
    try {
      final agent = Agent(store: store, llm: _client(up.base));
      final res = await _run(agent, pid, cid, '把这一章反复读，先别动笔');
      check('H/空转被硬停', res.errors.any((e) => e.contains('空转')),
          '${res.errors}');
      check('H/停下时讲清读了几次',
          res.errors.any((e) => e.contains('8 次')), '${res.errors}');
      check('H/没有一路烧到步数上限', up.hits.length <= 10, '${up.hits.length} 次请求');
    } finally {
      await up.server.close(force: true);
    }
  }
}

String ps2(ProjectStoreV2 store, String title) =>
    store.create(title, premise: '验收。').id;

LlmClient _client(String base) {
  final dir = Directory.systemTemp.createTempSync('snevol-e2e-prov-');
  File('${dir.path}/fake.json').writeAsStringSync(jsonEncode({
    'id': 'fake',
    'label': '假上游',
    'protocol': 'openai',
    'base_url': base,
    'auth': {'type': 'bearer', 'key_ref': 'FAKE_API_KEY'},
    'models': [
      {
        'id': 'main-model',
        'api_id': 'fake/main-model',
        'caps': ['chat', 'tools'],
        'ctx_in': 128000,
        'ctx_out': 8192,
      },
      {
        'id': 'drafter-model',
        'api_id': 'fake/drafter-model',
        'caps': ['chat', 'tools'],
        'ctx_in': 128000,
        'ctx_out': 8192,
      },
    ],
    'quirks': {'stream_usage': true},
  }));
  final reg = Registry(
    dirs: [dir.path],
    keyDir: dir.path,
    env: {'FAKE_API_KEY': 'sk-fake'},
  )..reload();
  return LlmClient(registry: reg);
}

/// 跑一轮，收集工具结果与错误。
class _Result {
  final List<String> toolResults = [];
  final List<String> errors = [];
  String answer = '';
}

Future<_Result> _run(Agent agent, String pid, String cid, String instruction) async {
  final r = _Result();
  await for (final ev in agent.run(
    bookId: pid,
    instruction: instruction,
    modelRef: 'fake/main-model',
    chapterId: cid,
  )) {
    if (ev.type == 'tool_result') r.toolResults.add('${ev.payload['preview'] ?? ''}');
    if (ev.type == 'error') r.errors.add('${ev.payload['message'] ?? ev.payload}');
    if (ev.type == 'final') r.answer = '${ev.payload['content'] ?? ''}';
    if (ev.type == 'stopped') r.errors.add('stopped: ${ev.payload['reason'] ?? ''}');
  }
  if (r.errors.isNotEmpty) stderr.writeln('[e2e] 错误：${r.errors.join(' | ')}');
  return r;
}
