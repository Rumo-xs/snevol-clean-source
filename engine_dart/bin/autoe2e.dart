// 任务树真机端到端：**一句话 → 前提 → 人物 → 大纲 → 两章正文**，全程不干预。
//
//   dart run bin/autoe2e.dart [模型] [章节数]
//
// 验的是「自主」这条线到底通不通：
//   1. 一句话能展开成完整任务并跑完
//   2. 每章过得了硬判据（字数/段落/视角/衔接）
//   3. 跑完的东西真的落盘，且进了决策台账
// 会花钱：约 8-10 次调用。章节数默认 2。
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

String _short(Object? v, [int n = 90]) {
  final s = '${v ?? ''}'.replaceAll('\n', ' ');
  return s.length <= n ? s : '${s.substring(0, n)}…';
}

Future<void> main(List<String> argv) async {
  final tmp = Directory.systemTemp.createTempSync('snevol-auto-');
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
  final local = LocalEngine(server);
  final model = argv.isNotEmpty ? argv.first : 'jethub/buddy/deepseek-v4.1-flash';
  final chapters = argv.length > 1 ? int.tryParse(argv[1]) ?? 2 : 2;
  stdout.writeln('模型：$model  章节数：$chapters');

  try {
    final book = await local.call('POST', '/v1/projects',
        body: {'title': '自动写作'}) as Map;
    final pid = (book['project'] as Map)['id'] as String;

    const goal = '写一本关于东北下岗潮的悬疑小说，主角是下岗女工，'
        '在旧厂房里发现了一批不该存在的账本。';
    final created = await local.call('POST', '/v1/projects/$pid/tasks',
        body: {'goal': goal, 'chapters': chapters, 'model': model}) as Map;
    final tid = (created['task'] as Map)['id'] as String;
    eq('任务建起来了', (created['task'] as Map)['nodes'] is List, true);
    stdout.writeln('任务 $tid 开始，节点 ${((created['task'] as Map)['nodes'] as List).length} 个');

    // 轮询到结束。任务在 JobQueue 里跑，这里只是等。
    final started = DateTime.now();
    var phase = '';
    var lastPrint = '';
    for (var i = 0; i < 400; i++) {
      await Future<void>.delayed(const Duration(seconds: 2));
      final got = await local.call('GET', '/v1/projects/$pid/tasks/$tid') as Map;
      final t = (got['task'] as Map).map((k, v) => MapEntry('$k', v));
      phase = '${t['phase']}';
      final nodes = (t['nodes'] as List?) ?? const [];
      final line = nodes
          .map((n) {
            final m = (n as Map);
            return '${m['title']}:${m['phase']}';
          })
          .join('  ');
      if (line != lastPrint) {
        final el = DateTime.now().difference(started).inSeconds;
        stdout.writeln('[${el}s] $phase  $line');
        lastPrint = line;
      }
      if (phase == 'done' || phase == 'failed' || phase == 'awaiting') break;
    }
    final elapsed = DateTime.now().difference(started).inSeconds;
    stdout.writeln('结束：phase=$phase  用时 ${elapsed}s');

    final finalTask =
        (await local.call('GET', '/v1/projects/$pid/tasks/$tid') as Map)['task']
            as Map;
    final nodes = (finalTask['nodes'] as List).cast<Map>();
    for (final n in nodes) {
      stdout.writeln('  ${n['title']} [${n['phase']}] ${_short(n['result'])}'
          '${'${n['error'] ?? ''}'.isEmpty ? '' : '  错误：${_short(n['error'])}'}');
    }

    eq('任务跑完了', phase, 'done');

    final book2 = store.get(pid)!;
    eq('大纲阶段建了 $chapters 章', book2.chapters.length, chapters);
    check('有前提', book2.premise.trim().length > 50, '${book2.premise.length} 字');
    // 只写 1 章时模型可能只给 2 个人物 —— 阈值跟着章节数走，不要写死 3
    final minCast = chapters >= 2 ? 3 : 2;
    check('有人物', book2.characters.length >= minCast, '${book2.characters.length} 个');

    // 人物内核四件：这是「剧情不靠外部事件推动」的前提
    final withWant = book2.characters.where((c) => c.want.isNotEmpty).toList();
    check('人物带上了欲望', withWant.length >= minCast, '${withWant.length} 个');
    check('至少两人想要的东西不同',
        withWant.map((c) => c.want).toSet().length >= 2,
        withWant.map((c) => '${c.name}:${c.want}').join(' / '));
    check('人物有缺陷', book2.characters.any((c) => c.flaw.isNotEmpty));

    // 文风锚点：写第 2 章时锚的应该是第 1 章的手感
    final style = analyzeBook(store, book2);
    stdout.writeln('文风：${style.promptBlock()}');
    check('全书能统计出文风', !style.isEmpty, '${style.sentences} 句');

    for (final ch in book2.ordered()) {
      final text = store.readChapter(pid, ch.id);
      final chars = countChars(text);
      check('${ch.display} 有正文', chars >= 1800, '$chars 字');
      check('${ch.display} 有摘要', ch.summary.trim().isNotEmpty, ch.summary);
      check('${ch.display} 有视角', ch.pov.isNotEmpty, ch.pov);
      final report = auditDraft(book2, ch, text);
      check('${ch.display} 过得了硬判据', !report.blocking, report.lines.join(' | '));
    }

    final decs = DecisionLog(store.root).all(pid);
    check('写过的章节进了决策台账', decs.length >= chapters,
        '${decs.length} 条：${decs.map((d) => d.goal).join(' / ')}');

    final tasks = TaskStore(store.root).list(pid);
    eq('任务落盘了', tasks.length, 1);
    eq('任务进度 100%', tasks.first.progress, 1.0);
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  if (_fails.isEmpty) {
    stdout.writeln('自动写作端到端 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
