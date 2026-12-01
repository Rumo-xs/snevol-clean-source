// 真机验收：一次指令写 5 章，看步数与 token 是否从 147 步 / 806 万降下来。
//
// 跑法：
//   SNEVOL_PROMPTS_DIR=<APP_ROOT>/engine_dart/prompts/zh \
//     dart run tool/_batch_live.dart ../.runtime/batch-probe 5
//
// 对照组（2026-11-20 老路径实测）：
//   5 章 = 70 + 77 = 147 步，输入 8,063,317 token，两轮重复执行。
// 判据：**总步数 <= 5 × (分段数+1)**，且全部 5 章落库、输入 token 显著下降。
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart' show UsageLog;
import '../lib/src/store.dart';
import '../lib/src/tools.dart';
import '../lib/src/write_batch.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/batch-probe' : args.first).absolute.path;
  Paths.homeOverride = home;
  Paths.assetsRoot = Directory('../engine').absolute.path;
  Paths.ensureDirs();
  _seedKeys();

  final n = args.length > 1 ? int.tryParse(args[1]) ?? 5 : 5;
  final modelRef =
      args.length > 2 ? args[2] : 'jethub/buddy/deepseek-v4.1-flash';

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(
    registry: reg,
    usage: UsageLog('${Paths.data}/usage.jsonl'),
  );

  final store = ProjectStore(Paths.projects);
  final book = store.create(
    '批量探针',
    premise: '顾长庚下山回到顾家，被当成山里来的野道士，族里要退婚。'
        '他带着罗盘，能看地脉、断病灶，只是在等一个当众开口的机会。',
    genre: '都市异能',
  );
  for (var i = 1; i <= n; i++) {
    store.addChapter(book.id, '第 $i 章');
  }

  final tools = Tools(store, llm: llm);
  final sw = Stopwatch()..start();
  var steps = 0;
  var notes = 0;
  var errors = 0;
  final ranges = <int>[for (var i = 1; i <= n; i++) i];

  print('=== 批量写章验收：$n 章 · $modelRef ===');
  await for (final ev in WriteBatch(
    store: store,
    llm: llm,
    tools: tools,
  ).run(
    bookId: book.id,
    instruction: '写1-$n章正文，每章800字左右',
    numbers: ranges,
    targetChars: 800,
    modelRef: modelRef,
  )) {
    if (ev.type == 'delegate_done') steps++;
    if (ev.type == 'sub_note') notes++;
    if (ev.type == 'error') {
      errors++;
      print('  ERROR ${ev.payload['message']}');
    }
    if (ev.type == 'route') {
      print('  ${ev.payload['hint']}');
    }
  }
  llm.close();

  final fresh = store.get(book.id)!;
  final words = [for (final c in fresh.ordered()) store.readChapter(book.id, c.id).length];
  final filled = words.where((w) => w > 100).length;
  print('耗时 ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');
  print('步数 $steps（正文落库次数） · 进度提示 $notes 条 · 错误 $errors');
  print('章节字数 $words · 已落库 $filled/$n');

  final ok = filled == n && errors == 0 && steps <= n * 3;
  print(ok ? '✓ 通过：没有进 agent 工具循环' : '✗ 未通过');
  exit(ok ? 0 : 2);
}

void _seedKeys() {
  final src = Directory('../.runtime/data/config/key');
  final dst = Directory(Paths.keyDir);
  if (!src.existsSync()) return;
  dst.createSync(recursive: true);
  for (final f in src.listSync().whereType<File>()) {
    final to = File('${dst.path}/${f.uri.pathSegments.last}');
    if (!to.existsSync()) f.copySync(to.path);
  }
  final pSrc = Directory('../.runtime/providers');
  final pDst = Directory('${Paths.home}/providers');
  if (!pSrc.existsSync()) return;
  pDst.createSync(recursive: true);
  for (final f in pSrc.listSync().whereType<File>()) {
    if (!f.path.endsWith('.json')) continue;
    final to = File('${pDst.path}/${f.uri.pathSegments.last}');
    if (!to.existsSync()) f.copySync(to.path);
  }
}
