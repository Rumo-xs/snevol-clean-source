// 偏好账本的真机端到端：**真模型**，只验一件事 ——
// 模型会不会在用户表达不满时主动调 `remember_preference`。
//
//   dart run bin/prefe2e.dart [模型]
//
// 为什么单独立一个：单测只能证明「记下来之后有效」，证明不了「它会不会记」。
// Python 版那个 router.py 的注释写过同样的教训 —— 模型不会自发做它该做的事，
// 光在提示词里写「请自行判断」是没用的。所以这条要用真模型验。
//
// 会花钱：两次 agent 调用，指令都很短。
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

String _short(Object? v, [int n = 100]) {
  final s = '${v ?? ''}'.replaceAll('\n', ' ');
  return s.length <= n ? s : '${s.substring(0, n)}…';
}

Future<void> main(List<String> argv) async {
  final tmp = Directory.systemTemp.createTempSync('snevol-prefe2e-');
  Paths.homeOverride = tmp.path;
  final projects = Directory('${tmp.path}/projects')..createSync(recursive: true);

  final repoRoot = File(Platform.script.toFilePath()).parent.parent.parent.path;
  final realKeyDir = '$repoRoot/.runtime/data/config/key';
  final providerDirs = [
    '$repoRoot/engine/providers',
    '$repoRoot/.runtime/providers',
  ];

  final store = ProjectStoreV2(projects.path);
  final registry = Registry(
      dirs: providerDirs, keyDir: realKeyDir, env: Platform.environment)
    ..reload();
  final server = EngineServer(token: '', store: store, registry: registry);
  final model = argv.isNotEmpty ? argv.first : 'jethub/buddy/deepseek-v4.1-flash';
  stdout.writeln('模型：$model');

  final local = LocalEngine(server);
  final ledger = PrefsLedger(store.root);

  try {
    final book = await local.call('POST', '/v1/projects',
        body: {'title': '偏好端到端', 'premise': '一个人的旧宅。'}) as Map;
    final pid = (book['project'] as Map)['id'] as String;
    final ch = await local.call('POST', '/v1/projects/$pid/chapters',
        body: {'title': '第一章'}) as Map;
    final cid = (ch['chapter'] as Map)['id'] as String;

    Future<(List<String>, String)> run(String instruction) async {
      final called = <String>[];
      String answer = '';
      await for (final ev in local.stream('POST', '/v1/agent/run', body: {
        'project_id': pid,
        'chapter_id': cid,
        'instruction': instruction,
        'model': model,
      })) {
        final t = '${ev['type']}';
        if (t == 'tool_call') called.add('${ev['name']}');
        if (t == 'final') answer = '${ev['content']}';
        if (t == 'error') check('没有报错', false, '${ev['message']}');
      }
      stdout.writeln('  工具=${called.join(",")}  回答=${_short(answer, 80)}');
      return (called, answer);
    }

    // A：用户表达不满 + 肯定 —— 该记
    stdout.writeln('[A] 用户提出写法要求');
    final (a, _) = await run('以后别再写内心独白了，情绪只给动作。另外刚才那段对话的调子是对的，照这个来。');
    check('A/调了 remember_preference', a.contains('remember_preference'), '$a');

    // 会话与决策必须在这一轮就落盘（Dart 重构时这一步丢过，是本次最大的洞）
    final turnsAfterA = ChatStore(store).load(pid);
    check('A/会话落盘了', turnsAfterA.length == 1, '${turnsAfterA.length} 条');
    check('A/会话带结论', '${turnsAfterA.first['answer'] ?? ''}'.trim().isNotEmpty);
    final decAfterA = DecisionLog(store.root).all(pid);
    check('A/决策台账落了一条', decAfterA.length == 1, '${decAfterA.length}');
    final decFile = File(DecisionLog(store.root).pathOf(pid));
    stdout.writeln('  decisions 文件 ${decFile.path} 存在=${decFile.existsSync()}');
    check('A/决策记了它做了什么',
        decAfterA.first.actions.isNotEmpty || decAfterA.first.refs.isNotEmpty,
        '${decAfterA.first.actions} / ${decAfterA.first.refs}');

    final rows = ledger.active(pid);
    check('A/账本里有条目', rows.isNotEmpty, '${rows.length}');
    if (rows.isNotEmpty) {
      final hit = rows.where((p) => p.text.contains('内心独白')).toList();
      check('A/记下了「内心独白」这条', hit.isNotEmpty,
          rows.map((p) => p.text).join(' | '));
      if (hit.isNotEmpty) {
        check('A/判成 ban 而不是 taste', hit.first.kind == 'ban', hit.first.kind);
      }
    }

    // B：纯提问 —— 不该记
    stdout.writeln('[B] 纯提问（不该产生新条目）');
    final before = ledger.active(pid).length;
    final (b, _) = await run('这本书现在写到第几章了？一句话回答。');
    final after = ledger.active(pid).length;
    check('B/没有多记', after == before, 'before=$before after=$after');
    stdout.writeln('  B 调用的工具：${b.join(",")}（没有 remember_preference 才对）');

    // C：下一轮 system 里真的带上了
    final pack = await local.call(
        'GET', '/v1/projects/$pid/context?chapter_id=$cid') as Map;
    final rules = (pack['rules'] as List?) ?? const [];
    check('C/上下文预览里能看到规矩', rules.isNotEmpty, '$rules');

    // D：记不记得自己上一轮干了什么 —— 会话回灌 + 决策注入合起来才成立
    stdout.writeln('[D] 问它上一轮做了什么');
    final (dTools, dAnswer) = await run('用一句话说：你上一轮在这本书里做了什么？');
    final turns = ChatStore(store).load(pid);
    check('D/三轮都落盘了', turns.length == 3, '${turns.length} 条');
    check('D/它答了话，不是空', dAnswer.trim().length > 10, _short(dAnswer));
    stdout.writeln('  D 调用的工具：${dTools.join(",")}');
    final decs = await local.call('GET', '/v1/projects/$pid/decisions') as Map;
    check('D/决策接口能读', ((decs['total'] as num?)?.toInt() ?? 0) >= 2,
        'total=${decs['total']}');
    final recent = (decs['recent'] as List?) ?? const [];
    check('D/recent 非空（下一轮就靠它注入）', recent.isNotEmpty, '$recent');
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  if (_fails.isEmpty) {
    stdout.writeln('偏好端到端 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
