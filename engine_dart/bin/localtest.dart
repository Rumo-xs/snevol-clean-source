// 进程内桥验收：不起任何 socket，直接调同一套路由。
//
//   dart run bin/localtest.dart
//
// 判据分三类：
//   1. 行为与 HTTP 一致（同一套校验：401 边界、422、404「不存在」、501 说明）
//   2. 端到端能建书、写章、检索、装配上下文
//   3. 快：比走 socket 少一层序列化与系统调用（顺手量一下）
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

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-local-');
  final store = ProjectStoreV2(tmp.path);
  // 注意：**不 start()** —— 不起 HTTP 服务，端口根本没绑定
  final server = EngineServer(token: '', store: store);
  final local = LocalEngine(server);

  try {
    // ---- 1. 基本调用
    final health = await local.call('GET', '/health') as Map;
    eq('local/健康检查', health['ok'], true);

    final created = await local.call('POST', '/v1/projects',
        body: {'title': '归墟', 'premise': '一个人回到旧宅。'}) as Map;
    final pid = (created['project'] as Map)['id'] as String;
    eq('local/建书', pid, '归墟');

    final ch = await local.call('POST', '/v1/projects/$pid/chapters',
        body: {'title': '第一章'}) as Map;
    final cid = (ch['chapter'] as Map)['id'] as String;
    eq('local/建章', cid, 'ch001');

    final text = '他推开门，屋里没有人。\n窗外的雨下了一整夜。';
    await local.call('PUT', '/v1/projects/$pid/chapters/$cid', body: {'content': text});
    final read = await local.call('GET', '/v1/projects/$pid/chapters/$cid') as Map;
    eq('local/正文往返', read['content'], text);

    // 改一次会留快照
    await local.call('PUT', '/v1/projects/$pid/chapters/$cid',
        body: {'content': '$text\n他又关上了门。'});
    final snaps = await local.call('GET', '/v1/projects/$pid/chapters/$cid/snapshots') as Map;
    eq('local/改动后留快照', (snaps['snapshots'] as List).length, 1);

    // ---- 2. 校验语义与 HTTP 一致
    var bad = 0;
    try {
      await local.call('POST', '/v1/projects', body: {'title': 123});
    } on LocalError catch (e) {
      bad = e.status;
    }
    eq('local/类型错误 422', bad, 422);

    var missing = 0;
    try {
      await local.call('GET', '/v1/projects/不存在的书');
    } on LocalError catch (e) {
      missing = e.status;
    }
    eq('local/项目不存在 404', missing, 404);

    // 技能导入缺参数：400 且说清要什么（不是 500，也不是静默成功）
    var badImport = 0;
    String badImportMsg = '';
    try {
      await local.call('POST', '/v1/projects/$pid/skills/import', body: <String, Object?>{});
    } on LocalError catch (e) {
      badImport = e.status;
      badImportMsg = e.message;
    }
    eq('local/技能导入缺参数 400', badImport, 400);
    check('local/400 说清要什么', badImportMsg.contains('SKILL.md'), badImportMsg);

    // 真正未实现的接口仍然是 501（JetHub 的未知子路由）
    var unsupported = 0;
    try {
      await local.call('GET', '/v1/jethub/nope');
    } on LocalError catch (e) {
      unsupported = e.status;
    }
    eq('local/未知 JetHub 接口 501', unsupported, 501);

    // JetHub 面板：宿主在就 200，不在就 503 —— 两种都算"接口通了"
    var jethubStatus = 200;
    try {
      final sum = await local.call('GET', '/v1/jethub/summary') as Map;
      check('local/JetHub 汇总体有字段', sum.containsKey('gateway'), '$sum');
    } on LocalError catch (e) {
      jethubStatus = e.status;
    }
    check('local/JetHub 返回 200 或 503', jethubStatus == 200 || jethubStatus == 503,
        '$jethubStatus');

    var route404 = 0;
    try {
      await local.call('GET', '/v1/完全没这个接口');
    } on LocalError catch (e) {
      route404 = e.status;
    }
    eq('local/未知路径 404', route404, 404);

    // ---- 3. 搜索 / 知识库 / 上下文 / 完整性
    final kb = await local.call('POST', '/v1/projects/$pid/knowledge/import',
        body: {'title': '人物', 'text': '# 沈砚\n沉默记仇，手腕有旧疤。', 'always': true}) as Map;
    check('local/知识入库', '${kb['id']}'.startsWith('k'), '${kb['id']}');

    final hits = await local.call('GET',
        '/v1/projects/$pid/knowledge/search?q=${Uri.encodeComponent('旧疤')}') as Map;
    check('local/知识检索命中', (hits['hits'] as List).isNotEmpty, '$hits');

    final block = await local.call('GET', '/v1/projects/$pid/knowledge-block') as Map;
    check('local/always 注入', '${block['text']}'.contains('沈砚'), '${block['text']}');

    final ctx = await local.call('GET', '/v1/projects/$pid/context?chapter_id=$cid') as Map;
    check('local/上下文有 token 估算', (ctx['used'] as int) > 0, '$ctx');
    final parts = (ctx['parts'] as List).cast<Map>();
    check('local/上下文分段', parts.any((p) => p['key'] == 'knowledge'), '$parts');

    final found = await local.call('POST', '/v1/projects/$pid/find',
        body: {'q': '雨'}) as Map;
    check('local/全文搜索', (found['total'] as int) >= 1, '$found');

    final healthReport = await local.call('GET', '/v1/projects/$pid/health') as Map;
    eq('local/完整性无问题', healthReport['ok'], true);

    // ---- 4. SSE：不建连接也能流
    final events = <String>[];
    await for (final ev in local.stream('POST', '/v1/agent/run',
        body: {'project_id': pid, 'instruction': '看下大纲', 'model': ''})) {
      events.add('${ev['type']}');
    }
    check('local/SSE 有事件', events.isNotEmpty, '$events');
    check('local/SSE 无模型时报错而不是静默', events.contains('error'), '$events');

    // ---- 5. 速度：本地调用不该有 socket 开销
    final watch = Stopwatch()..start();
    for (var i = 0; i < 50; i++) {
      await local.call('GET', '/v1/projects');
    }
    watch.stop();
    final perCall = watch.elapsedMicroseconds / 50 / 1000;
    stdout.writeln('  本地调用平均 ${perCall.toStringAsFixed(2)} ms/次（含 JSON 解析）');
    check('local/单次调用 < 5ms', perCall < 5, '$perCall ms');
  } finally {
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
