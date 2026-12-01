// 端点覆盖扫描：把前端会调的路由全部打一遍，断言**没有 404、没有 500**。
//
// 为什么这条比单点测试重要：界面上一句「引擎错误」可能是 404（漏实现）、
// 500（崩了）或 409（没配模型）—— 用户分不清，我也分不清。所以先把
// 「每个路径都有明确答复」这件事钉死，再谈业务正确。
//
//   dart run bin/routetest.dart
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

late int _port;
const _token = 'sweep';

Future<(int, String)> call(String method, String path, {Object? body}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final req = await client.openUrl(method, Uri.parse('http://127.0.0.1:$_port$path'));
    req.headers.set('x-snevol-token', _token);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    return (resp.statusCode, text.length > 200 ? text.substring(0, 200) : text);
  } finally {
    client.close(force: true);
  }
}

/// 取一条 JSON 回来做形状检查（上面那轮只判状态码）。
Future<Map<String, Object?>> _get(String path) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse('http://127.0.0.1:$_port$path'));
    req.headers.set('x-snevol-token', _token);
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    final v = jsonDecode(text);
    return v is Map ? v.map((k, x) => MapEntry('$k', x)) : <String, Object?>{};
  } finally {
    client.close(force: true);
  }
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-sweep-');
  final store = ProjectStoreV2(tmp.path);
  final book = store.create('扫描书', premise: '一句话前提。');
  final ch = store.addChapter(book.id, '第一章');
  store.writeChapter(book.id, ch.id, '他推开门。\n屋里没有人。\n雨下了一夜。');
  KnowledgeBase(store).addDoc(book.id, title: '设定', text: '沈砚：沉默记仇。', always: true);

  final server = EngineServer(token: _token, store: store);
  await server.start();
  _port = server.boundPort;
  final pid = book.id;
  final cid = ch.id;

  // 前端会调的路径清单（method, path, body）。漏一个就会在界面上变成一个哑掉的按钮。
  final routes = <(String, String, Object?)>[
    ('GET', '/health', null),
    ('GET', '/openapi.json', null),
    ('GET', '/v1/providers', null),
    ('GET', '/v1/providers/meta', null),
    ('GET', '/v1/prefs', null),
    ('PUT', '/v1/prefs', {'x': 1}),
    ('GET', '/v1/prefs/agent', null),
    ('PUT', '/v1/prefs/agent', {'effort': 'low'}),
    ('GET', '/v1/prefs/model', null),
    ('GET', '/v1/usage', null),
    ('GET', '/v1/usage/recent?limit=10', null),
    ('GET', '/v1/workspace/tree', null),
    ('POST', '/v1/projects/$pid/bible', null),
    ('GET', '/v1/projects', null),
    ('POST', '/v1/projects', {'title': '新书'}),
    ('GET', '/v1/projects/$pid', null),
    ('POST', '/v1/projects/$pid/rename', {'title': '扫描书'}),
    ('GET', '/v1/projects/$pid/export?format=md', null),
    ('POST', '/v1/projects/$pid/find', {'q': '雨'}),
    ('GET', '/v1/projects/$pid/health', null),
    ('GET', '/v1/projects/$pid/context?chapter_id=$cid', null),
    ('GET', '/v1/projects/$pid/bible', null),
    ('POST', '/v1/projects/$pid/bible/build', null),
    ('GET', '/v1/projects/$pid/chat', null),
    ('POST', '/v1/projects/$pid/chapters', {'title': '第二章'}),
    ('GET', '/v1/projects/$pid/chapters/$cid', null),
    ('PUT', '/v1/projects/$pid/chapters/$cid', {'content': '改过的正文。'}),
    ('GET', '/v1/projects/$pid/chapters/$cid/snapshots', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/restore', {'stamp': '20000101-000000-000'}),
    ('GET', '/v1/projects/$pid/chapters/$cid/plan', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/plan', {'pov': '', 'beats': ['一', '二']}),
    ('GET', '/v1/projects/$pid/chapters/$cid/spans', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/apply', {'start': 0, 'end': 1, 'text': '他'}),
    ('POST', '/v1/projects/$pid/chapters/$cid/impact', {'entities': ['他']}),
    ('POST', '/v1/projects/$pid/chapters/$cid/summary', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/review', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/rewrite', {'instruction': '更紧', 'selection': '他推开门。'}),
    ('POST', '/v1/projects/$pid/transform', {'op': 'indent'}),
    ('POST', '/v1/projects/$pid/continue/plan', {'chapter_id': cid, 'instruction': ''}),
    ('POST', '/v1/projects/$pid/continue/write', {'chapter_id': cid, 'instruction': ''}),
    ('GET', '/v1/projects/$pid/knowledge', null),
    ('POST', '/v1/projects/$pid/knowledge/import', {'title': '人物', 'text': '陈屿：建筑师。'}),
    ('GET', '/v1/projects/$pid/knowledge/search?q=建筑师', null),
    ('POST', '/v1/projects/$pid/knowledge/rebuild', null),
    ('GET', '/v1/projects/$pid/knowledge-block', null),
    ('GET', '/v1/projects/$pid/knowledge/k001', null),
    ('DELETE', '/v1/projects/$pid/knowledge/k001', null),
    ('POST', '/v1/projects/$pid/skills/import', {
      'content': '---\nname: 测试技能\ndescription: 单元测试用\n---\n# 测试技能\n',
      'auto_load': true,
    }),
    ('GET', '/v1/projects/$pid/skills', null),
    ('GET', '/v1/projects/$pid/skills/skill', null),
    ('GET', '/v1/projects/$pid/skills/skill/file?path=SKILL.md', null),
    ('PUT', '/v1/projects/$pid/skills/skill', {'enabled': false}),
    ('POST', '/v1/projects/$pid/skills/skill/reload', null),
    ('GET', '/v1/projects/$pid/skills-preview', null),
    ('DELETE', '/v1/projects/$pid/skills/skill', null),
    ('GET', '/v1/projects/$pid/traces', null),
    ('POST', '/v1/import/preview', {'text': '第一章 起点\n他推开门。\n第二章 门后\n楼梯。'}),
    ('POST', '/v1/import/commit', {'title': '导入书', 'text': '第一章 起点\n他推开门。'}),
    ('POST', '/v1/agent/run', {'project_id': pid, 'instruction': '看下大纲', 'model': ''}),
    ('POST', '/v1/llm/stream', {'messages': [{'role': 'user', 'content': '你好'}], 'model': ''}),
    ('GET', '/v1/jethub/summary', null),
    ('GET', '/v1/jethub/overview', null),
    ('GET', '/v1/jethub/channels', null),
    ('GET', '/v1/jethub/accounts?channel=buddy', null),
    ('GET', '/v1/jethub/accounts?channel=buddy&credits=1', null),
    ('GET', '/v1/credits/ledger', null),
    ('GET', '/v1/credits/run/1', null),
    ('POST', '/v1/agents/write', {'project_id': pid}),
  ];

  try {
    for (final (method, path, body) in routes) {
      final (status, text) = await call(method, path, body: body);
      // 404 允许出现在「资源不存在」这种正常情况（快照 id 过期、文档已删），
      // 但必须是**我们自己写的** 404（带中文原因）；路由漏实现的 404 是 "not found"。
      final explained404 = status == 404 && !text.contains('"not found"');
      final ok = status != 500 && (status != 404 || explained404);
      check('$method $path', ok, 'HTTP $status $text');
      if (!ok) stdout.writeln('  ✗ $method $path → $status $text');
    }
    // ---- 形状契约：界面按这些字段解析，类型错了界面直接白屏
    // （真事故：/v1/providers 回了 models 的**个数**，界面抛
    //  「type 'int' is not a subtype of type 'List<dynamic>?'」）
    final prov = await _get('/v1/providers');
    final list = (prov['providers'] as List?) ?? const [];
    check('形状/providers 是数组', prov['providers'] is List, '${prov.keys}');
    if (list.isNotEmpty) {
      final p0 = list.first as Map;
      for (final key in ['id', 'label', 'protocol', 'base_url', 'enabled',
                         'source', 'has_key', 'key_masked', 'auth', 'models']) {
        check('形状/provider.$key 存在', p0.containsKey(key), '$p0');
      }
      check('形状/models 是数组', p0['models'] is List, '${p0['models'].runtimeType}');
      final ms = p0['models'] as List? ?? const [];
      if (ms.isNotEmpty) {
        final m0 = ms.first as Map;
        for (final key in ['id', 'label', 'caps', 'ctx_in', 'ctx_out']) {
          check('形状/model.$key 存在', m0.containsKey(key), '$m0');
        }
      }
    }
    final ctx = await _get('/v1/projects/$pid/context');
    check('形状/context.parts 是数组', ctx['parts'] is List, '${ctx.keys}');
    check('形状/context.limit 有值', (ctx['limit'] as num? ?? 0) > 0, '${ctx['limit']}');
    final cps = (ctx['parts'] as List?) ?? const [];
    if (cps.isNotEmpty) {
      check('形状/context.part.tokens 有值', (cps.first as Map).containsKey('tokens'),
          '${cps.first}');
    }
  } finally {
    await server.stop();
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  final total = _pass + _fails.length;
  if (_fails.isEmpty) {
    stdout.writeln('全部通过：$total 条路由都有明确答复（无 404 / 无 500）');
    exit(0);
  }
  stdout.writeln('通过 $_pass / $total，失败 ${_fails.length}：');
  for (final f in _fails) {
    stdout.writeln('  ✗ $f');
  }
  exit(1);
}
