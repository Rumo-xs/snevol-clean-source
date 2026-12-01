// 走一遍真实路由：POST /v1/projects/{pid}/knowledge，看它到底返回什么。
//
// 存储层单独测过是好的（`_kb_probe`），所以问题只可能在路由或前端。
// 这里用 LocalEngine 直调路由，和界面点「新建」走的是同一条路。
//
// 跑法：dart run tool/_kb_route_probe.dart "../.runtime/write-e2e" 6
import 'dart:io';

import '../lib/src/http_api.dart';
import '../lib/src/paths.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/write-e2e' : args.first).absolute.path;
  Paths.homeOverride = home;
  final pid = args.length > 1 ? args[1] : '6';

  final store = ProjectStore(Paths.projects);
  // 不起 jethub、不监听端口：只借它的路由表。
  // token 传空 —— 路由里 `token.isNotEmpty` 为假时跳过 x-snevol-token 校验，
  // 探针不经过 socket，本来也拿不到运行时 token。
  final server = EngineServer(token: '', store: store, autoStartJethub: false);
  final local = LocalEngine(server);

  Future<void> tryIt(String label, String method, String path, Object? body) async {
    try {
      final r = await local.call(method, path, body: body);
      final s = '$r';
      stdout.writeln('✓ $label → ${s.length > 300 ? '${s.substring(0, 300)}…' : s}');
    } catch (e) {
      stdout.writeln('✗ $label → $e');
    }
  }

  final base = '/v1/projects/$pid/knowledge';

  // 1. 带正文新建（正常路径）
  await tryIt('带 content 新建', 'POST', base, {
    'title': '路由探针·有正文',
    'content': '第一段。\n\n第二段。',
    'kind': 'doc',
    'scope': 'global',
    'tags': <String>[],
    'always': false,
  });

  // 2. 只有标题，没有 content —— 界面上「先建个空资料再写」就是这个形状
  await tryIt('只给 title 新建', 'POST', base, {
    'title': '路由探针·空正文',
    'kind': 'doc',
    'scope': 'global',
  });

  // 3. 只给 content，不给 title
  await tryIt('只给 content 新建', 'POST', base, {
    'content': '没标题的正文',
  });

  // 4. 列一下，看前三条有没有落地
  await tryIt('列表', 'GET', base, null);
}
