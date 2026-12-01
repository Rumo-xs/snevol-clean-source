// 真机端到端：**真模型、真网关、真落盘**，只把书库和运行态放进临时目录。
//
//   dart run bin/e2e.dart [模型]
//
// 与其它测试的区别：别的都是假上游/假余额，这一个会真的花钱。
// 所以刻意把 prompt 压到最短、max_tokens 压到最小，只验证"链路通不通"：
//   1. 厂商声明 + 密钥真的解析出来了（auth.key_ref）
//   2. 非流式调用能拿到正文与 usage
//   3. 流式调用能边收边发，收尾有 usage
//   4. Agent 真的会调工具（write_chapter），并把正文写进书里
//   5. 用量账本与积分账本都留下了记录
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

String _short(Object? v, [int n = 160]) {
  final s = '${v ?? ''}'.replaceAll('\n', ' ');
  return s.length <= n ? s : '${s.substring(0, n)}…';
}

Future<void> main(List<String> argv) async {
  final tmp = Directory.systemTemp.createTempSync('snevol-e2e-');
  // 运行态隔离：账本、用量、快照都写临时目录，别污染真实 runtime
  Paths.homeOverride = tmp.path;
  final projects = Directory('${tmp.path}/projects')..createSync(recursive: true);

  // 密钥目录用**真实的**（只读），其余全临时
  final repoRoot = File(Platform.script.toFilePath()).parent.parent.parent.path;
  final realKeyDir = '$repoRoot/.runtime/data/config/key';
  // 内置目录里的 jethub 只有协议声明（models 为空），真正的模型列表由宿主写进
  // 运行态的 providers/ —— 两个都要读，后者覆盖前者。
  final providerDirs = [
    '$repoRoot/engine/providers',
    '$repoRoot/.runtime/providers',
  ];

  final store = ProjectStoreV2(projects.path);
  final registry = Registry(dirs: providerDirs, keyDir: realKeyDir, env: Platform.environment)
    ..reload();
  final server = EngineServer(token: '', store: store, registry: registry);

  final model = argv.isNotEmpty ? argv.first : 'jethub/buddy/deepseek-v4.1-flash';
  stdout.writeln('模型：$model');

  try {
    // ---- 0. 目录与密钥
    final withKey = [
      for (final p in registry.all)
        if (registry.keyFor(p.id) != null) p.id
    ];
    stdout.writeln('有密钥的厂商：$withKey');
    check('厂商/至少一家有密钥', withKey.isNotEmpty, '$withKey');
    final hit = registry.resolve(model);
    check('厂商/能解析 $model', hit != null, '$model');
    if (hit == null) throw StateError('模型不存在，先确认 providers 目录');
    eq('厂商/协议', hit.$1.protocol, 'openai');
    check('厂商/密钥可用', registry.keyFor(hit.$1.id) != null);

    final local = LocalEngine(server);

    // ---- 1. 非流式（走库里那条路，不经 SSE）
    var t = DateTime.now();
    final llm = LlmClient(registry: registry, usage: UsageLog('${tmp.path}/usage.jsonl'));
    final (reply, spec, mdl) = await llm.call(
      modelRef: model,
      messages: [
        {'role': 'user', 'content': '只回复两个字：收到'}
      ],
      // 思考型模型（deepseek-v4.1-flash 这类）光思维链就要几百 token，
      // 给 16 会拿到 usage 正常但正文空 —— 那是参数问题，不是链路不通。
      maxTokens: 256,
      purpose: 'e2e.call',
    );
    final ms = DateTime.now().difference(t).inMilliseconds;
    stdout.writeln('非流式：${ms}ms  ${spec.id}/${mdl.id}  '
        'in=${reply.usage.input} out=${reply.usage.output}  '
        '正文=「${_short(reply.content, 40)}」');
    check('非流式/有正文', reply.content.trim().isNotEmpty, _short(reply.content));
    check('非流式/有 usage', reply.usage.input > 0 && reply.usage.output > 0,
        '${reply.usage.toJson()}');

    // ---- 2. 流式（经本地路由）
    t = DateTime.now();
    var firstByte = -1;
    final pieces = <String>[];
    Map<String, Object?>? done;
    await for (final ev in local.stream('POST', '/v1/llm/stream', body: {
      'messages': [
        {'role': 'user', 'content': '用一句话写一个雨夜的开头'}
      ],
      'model': model,
      'max_tokens': 256,
      'task': 'e2e.stream',
    })) {
      if (firstByte < 0) firstByte = DateTime.now().difference(t).inMilliseconds;
      if (ev['type'] == 'delta') pieces.add('${ev['content'] ?? ''}');
      if (ev['type'] == 'done') done = ev;
      if (ev['type'] == 'error') {
        check('流式/没有报错', false, '${ev['message']}');
      }
    }
    final total = DateTime.now().difference(t).inMilliseconds;
    stdout.writeln('流式：首字 ${firstByte}ms / 总共 ${total}ms / '
        '${pieces.length} 片 / 正文=「${_short(pieces.join(), 60)}」');
    check('流式/收到分片', pieces.isNotEmpty, '${pieces.length}');
    check('流式/有首字延迟记录', firstByte >= 0, '$firstByte');
    check('流式/有收尾帧', done != null);
    if (done != null) {
      final usage = (done['usage'] as Map?) ?? const {};
      check('流式/有 usage', (usage['in'] as num? ?? 0) > 0, '$usage');
    }

    // ---- 3. Agent 真的会调工具
    final book = await local.call('POST', '/v1/projects',
        body: {'title': 'E2E 测试书', 'premise': '一个人回到旧宅。'}) as Map;
    final pid = (book['project'] as Map)['id'] as String;
    final ch = await local.call('POST', '/v1/projects/$pid/chapters',
        body: {'title': '第一章'}) as Map;
    final cid = (ch['chapter'] as Map)['id'] as String;

    t = DateTime.now();
    final kinds = <String>[];
    final tools = <String>[];
    Map<String, Object?>? finalEv;
    await for (final ev in local.stream('POST', '/v1/agent/run', body: {
      'project_id': pid,
      'chapter_id': cid,
      'instruction': '调用 write_chapter，把「他推开门，雨声灌进来。」写进 $cid，然后一句话汇报。',
      'model': model,
    })) {
      final type = '${ev['type']}';
      kinds.add(type);
      if (type == 'tool_call') tools.add('${ev['name']}');
      if (type == 'final') finalEv = ev;
      if (type == 'error') check('Agent/没有报错', false, '${ev['message']}');
    }
    final agentMs = DateTime.now().difference(t).inMilliseconds;
    final text = store.readChapter(pid, cid);
    stdout.writeln('Agent：${agentMs}ms 事件=${kinds.join(",")} 工具=${tools.join(",")}');
    stdout.writeln('      落盘正文=「${_short(text, 80)}」');
    check('Agent/调用了写章工具', tools.contains('write_chapter'), '$tools');
    check('Agent/正文真的写进去了', text.contains('雨声'), _short(text));
    check('Agent/有结论', finalEv != null, '${kinds.last}');

    // ---- 4. 账本
    final usagePage = await local.call('GET', '/v1/usage?project_id=$pid') as Map;
    final rows = server.ledger.entries();
    stdout.writeln('用量：$usagePage');
    stdout.writeln('积分账本：${rows.length} 条  '
        '${rows.isEmpty ? '(无净消耗或首轮无基线)' : rows.map((e) => e['used']).toList()}');
    check('账本/用量有记录', ((usagePage['calls'] as num?)?.toInt() ?? 0) > 0, '$usagePage');
    // 积分账本可能为空（首轮无基线 / 缓存命中零消耗），只要求"结构对"
    final page = await local.call('GET', '/v1/credits/ledger?channel=buddy') as Map;
    check('账本/积分页结构正确',
        page.containsKey('count') && page.containsKey('entries'), '$page');
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  final totalChecks = _pass + _fails.length;
  if (_fails.isEmpty) {
    stdout.writeln('\n✅ 端到端全部通过：$totalChecks 项');
    exit(0);
  }
  stdout.writeln('\n❌ 通过 $_pass / $totalChecks，失败 ${_fails.length}：');
  for (final f in _fails) {
    stdout.writeln('  ✗ $f');
  }
  exit(1);
}

