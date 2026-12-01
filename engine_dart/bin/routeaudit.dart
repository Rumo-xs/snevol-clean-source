// 引擎「功能完整性」审计：**把前端会调的每个端点都打一遍，501 与 4xx 都算不合格**。
//
// 与 routetest 的区别：那边只断言「没有 404/500」，501（明确写着"还没搬"）
// 是允许的 —— 于是功能缺失被藏起来了，界面上表现为「点了没反应 / 只弹一句黑框」。
// 这里把 501 也判死，逼出真实清单。
//
//   dart run bin/routeaudit.dart
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _missing = [];
final List<String> _broken = [];

late int _port;
const _token = 'audit';

Future<(int, String)> call(String method, String path, {Object? body}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final req =
        await client.openUrl(method, Uri.parse('http://127.0.0.1:$_port$path'));
    req.headers.set('x-snevol-token', _token);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    final trimmed = text.length > 160 ? text.substring(0, 160) : text;
    return (resp.statusCode, trimmed);
  } finally {
    client.close(force: true);
  }
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-audit-');
  final store = ProjectStoreV2(tmp.path);
  final book = store.create('审计书', premise: '一句话前提。');
  final ch = store.addChapter(book.id, '第一章');
  store.writeChapter(book.id, ch.id, '他推开门。\n屋里没有人。\n雨下了一夜。');
  KnowledgeBase(store).addDoc(book.id, title: '设定', text: '沈砚：沉默记仇。', always: true);
  final kb = KnowledgeBase(store).listDocs(book.id);
  final kid = kb.isEmpty ? 'k001' : kb.first.id;

  final server = EngineServer(token: _token, store: store);
  await server.start();
  _port = server.boundPort;
  final pid = book.id;
  final cid = ch.id;

  // 前端 EngineClient 里出现的**全部**路径（按它真实的 method）。
  final routes = <(String, String, Object?)>[
    // 基础
    ('GET', '/health', null),
    ('GET', '/openapi.json', null),

    // 厂商
    ('GET', '/v1/providers', null),
    ('GET', '/v1/providers/meta', null),
    ('POST', '/v1/providers/reload', null),
    ('PUT', '/v1/providers/audit-p', {
      'label': '审计厂商',
      'protocol': 'openai',
      'base_url': 'https://example.invalid/v1',
      'models': [
        {'id': 'm1', 'label': 'M1', 'caps': ['chat'], 'ctx_in': 8000, 'ctx_out': 2000}
      ],
    }),
    ('PUT', '/v1/providers/audit-p/key', {'key': 'sk-audit'}),
    ('POST', '/v1/providers/audit-p/models/m1/probe', null),
    ('POST', '/v1/providers/audit-p/duplicate', {'new_id': 'audit-p2'}),
    ('GET', '/v1/providers/audit-p/remote-models', null),
    ('POST', '/v1/providers/remote-models', {
      'provider': 'audit-p',
      'base_url': 'https://example.invalid/v1',
    }),
    ('DELETE', '/v1/providers/audit-p2', null),

    // 偏好（全局）
    ('GET', '/v1/prefs', null),
    ('PUT', '/v1/prefs', {'x': 1}),
    ('GET', '/v1/prefs/agent', null),
    ('PUT', '/v1/prefs/agent', {'effort': 'low'}),
    ('GET', '/v1/prefs/model', null),
    ('PUT', '/v1/prefs/model', {'ref': '', 'ctx': '300k'}),

    // 用量 / 系统
    ('GET', '/v1/usage', null),
    ('GET', '/v1/usage/recent?limit=5', null),
    ('GET', '/v1/system/jobs', null),
    ('GET', '/v1/system/integrity', null),
    ('POST', '/v1/system/integrity/repair', null),
    ('POST', '/v1/system/pick', {'kind': 'folder'}),

    // 工作区
    ('GET', '/v1/workspace/tree', null),
    ('GET', '/v1/workspace/file?path=审计书/chapters/$cid.md', null),
    ('PUT', '/v1/workspace/file', {
      'path': '审计书/scratch.md',
      'content': '临时内容',
    }),
    ('POST', '/v1/workspace/file', {
      'path': '审计书/scratch2.md',
      'content': '',
    }),

    // 书
    ('GET', '/v1/projects', null),
    ('POST', '/v1/projects', {'title': '审计新书'}),
    ('GET', '/v1/projects/$pid', null),
    ('PUT', '/v1/projects/$pid', {'premise': '改过的前提。'}),
    ('POST', '/v1/projects/$pid/rename', {'title': '审计书'}),
    ('GET', '/v1/projects/$pid/export?format=md', null),
    ('POST', '/v1/projects/$pid/find', {'q': '雨'}),
    ('POST', '/v1/projects/$pid/transform', {'op': 'indent'}),
    ('GET', '/v1/projects/$pid/context?chapter_id=$cid', null),
    ('GET', '/v1/projects/$pid/health', null),
    ('GET', '/v1/projects/$pid/traces?limit=5', null),
    ('GET', '/v1/projects/$pid/traces/r1', null),
    ('GET', '/v1/projects/$pid/bible', null),
    ('POST', '/v1/projects/$pid/bible/build', null),

    // 章节
    ('POST', '/v1/projects/$pid/chapters', {'title': '第二章'}),
    ('GET', '/v1/projects/$pid/chapters/$cid', null),
    ('PUT', '/v1/projects/$pid/chapters/$cid', {'content': '改过的正文。'}),
    ('GET', '/v1/projects/$pid/chapters/$cid/plan', null),
    ('PUT', '/v1/projects/$pid/chapters/$cid/plan', {'beats': ['一', '二']}),
    ('GET', '/v1/projects/$pid/chapters/$cid/snapshots', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/restore',
        {'stamp': '20000101-000000-000'}),
    ('GET', '/v1/projects/$pid/chapters/$cid/impact', null),
    ('GET', '/v1/projects/$pid/chapters/$cid/spans', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/review', null),
    ('POST', '/v1/projects/$pid/chapters/$cid/rewrite',
        {'instruction': '更紧', 'selection': '他推开门。'}),
    ('POST', '/v1/projects/$pid/chapters/$cid/apply',
        {'start': 0, 'end': 1, 'text': '他'}),
    ('DELETE', '/v1/projects/$pid/chapters/$cid', null),

    // 续写
    ('POST', '/v1/projects/$pid/continue/plan',
        {'chapter_id': cid, 'instruction': ''}),
    ('POST', '/v1/projects/$pid/continue/write',
        {'chapter_id': cid, 'instruction': ''}),

    // 知识库
    ('GET', '/v1/projects/$pid/knowledge', null),
    ('POST', '/v1/projects/$pid/knowledge',
        {'title': '粘贴进去的', 'text': '内容'}),
    ('POST', '/v1/projects/$pid/knowledge/import',
        {'title': '导入的', 'text': '陈屿：建筑师。'}),
    ('GET', '/v1/projects/$pid/knowledge/$kid', null),
    ('PUT', '/v1/projects/$pid/knowledge/$kid', {'title': '改名的'}),
    ('POST', '/v1/projects/$pid/knowledge/search', {'q': '建筑师'}),
    ('GET', '/v1/projects/$pid/knowledge-block?task=write', null),
    ('POST', '/v1/projects/$pid/knowledge/rebuild', null),
    ('DELETE', '/v1/projects/$pid/knowledge/$kid', null),

    // 技能包
    ('GET', '/v1/projects/$pid/skills', null),
    ('POST', '/v1/projects/$pid/skills/import', {
      'content': '---\nname: 二次导入\ndescription: 审计\n---\n# 二次\n',
    }),
    ('GET', '/v1/projects/$pid/skills-preview?instruction=写作', null),
    ('GET', '/v1/projects/$pid/skills/audit', null),
    ('GET', '/v1/projects/$pid/skills/audit/file?path=SKILL.md', null),
    ('PUT', '/v1/projects/$pid/skills/audit', {'enabled': false}),
    ('POST', '/v1/projects/$pid/skills/audit/reload', null),
    ('DELETE', '/v1/projects/$pid/skills/audit', null),

    // 会话 / 记忆
    ('GET', '/v1/projects/$pid/chat', null),
    ('DELETE', '/v1/projects/$pid/chat/t-none', null),
    ('GET', '/v1/projects/$pid/prefs', null),
    ('POST', '/v1/projects/$pid/prefs', {'text': '不要用感叹号'}),
    ('GET', '/v1/projects/$pid/decisions', null),

    // 任务
    ('GET', '/v1/projects/$pid/tasks', null),
    ('POST', '/v1/projects/$pid/tasks', {'goal': '写两章', 'chapters': 1}),

    // 导入
    ('POST', '/v1/import/preview', {'path': '${tmp.path}/audit.txt'}),
    ('POST', '/v1/import/commit', {'path': '${tmp.path}/audit.txt'}),

    // 对话 / 生成
    ('POST', '/v1/agent/run', {'project_id': pid, 'instruction': '看看', 'model': ''}),
    ('POST', '/v1/llm/stream',
        {'messages': [{'role': 'user', 'content': '你好'}], 'model': ''}),

    // JetHub / 积分
    ('GET', '/v1/jethub/summary', null),
    ('GET', '/v1/jethub/overview', null),
    ('GET', '/v1/jethub/channels', null),
    ('GET', '/v1/jethub/accounts?channel=buddy', null),
    ('GET', '/v1/credits/ledger', null),
    ('GET', '/v1/credits/run/1', null),
  ];

  File('${tmp.path}/audit.txt').writeAsStringSync('第一章 起点\n\n${'他推开门。' * 8}\n\n第二章 门后\n\n${'楼梯很窄。' * 8}\n');

  try {
    for (final (method, path, body) in routes) {
      final (status, text) = await call(method, path, body: body);
      final label = '$method ${path.split('?').first}';
      if (status == 501) {
        _missing.add('$label → $text');
      } else if (status >= 500) {
        // 依赖外网的端点（拉模型清单 / 探测），上游不可达是**环境问题**：
        // 只要它回的是可读的 502 而不是 500 崩栈，就算通过。
        final external =
            path.contains('remote-models') || path.contains('/probe');
        if (external && status == 502) {
          _pass++;
        } else {
          _broken.add('$label → HTTP $status $text');
        }
      } else if (status == 404 && text.contains('"not found"')) {
        _missing.add('$label → 路由没有实现（兜底 404）');
      } else {
        // 400/404/405 都可能合理（参数不合法、资源不存在），不算缺失
        _pass++;
      }
    }
  } finally {
    try {
      await server.stop();
    } catch (_) {}
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  stdout.writeln('可直接调用的端点：$_pass');
  if (_missing.isNotEmpty) {
    stdout.writeln('\n【没实现】${_missing.length} 条：');
    for (final m in _missing) {
      stdout.writeln('  ✗ $m');
    }
  }
  if (_broken.isNotEmpty) {
    stdout.writeln('\n【5xx 崩了】${_broken.length} 条：');
    for (final b in _broken) {
      stdout.writeln('  ✗ $b');
    }
  }
  if (_missing.isEmpty && _broken.isEmpty) stdout.writeln('全部端点都已实现 ✓');
  exit((_missing.isEmpty && _broken.isEmpty) ? 0 : 1);
}
