// 增强 agent 实测：预装材料 + 收窄工具之后，写一章要几步。
//
// 判据三样：
//   1. 模型往返次数（thinking 事件数）—— 目标 2–4，不是 20+
//   2. 工具序列 —— 应该只有一次 write_chapter，不该有 read_knowledge ×9
//   3. 落盘是否真的写进去了
//
// 跑法：dart run tool/_agent_write_e2e.dart "../.runtime/write-e2e" "指令" 门后
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';
import '../lib/src/tools.dart';
import '../lib/src/write_pack.dart';
import '../lib/src/write_plan.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/write-e2e' : args[0]).absolute.path;
  Paths.homeOverride = home;
  final instruction =
      args.length > 1 ? args[1] : '润色下第11章，保证剧情不变下使其描写更生动';
  final pid = args.length > 2 ? args[2] : '门后';

  final store = ProjectStoreV2(Paths.projects);
  final book = store.get(pid);
  if (book == null) {
    stderr.writeln('书 $pid 不存在');
    exit(2);
  }
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final tools = Tools(store);

  final sw0 = Stopwatch()..start();
  final plan = await planWrite(
    llm: llm,
    book: book,
    instruction: instruction,
    modelRef: 'jethub/buddy/deepseek-v4.1-flash',
  );
  final intent = plan.toIntent();
  stdout.writeln('[plan] ${plan.action} · ${plan.summary}（${sw0.elapsedMilliseconds}ms）');

  final cid = intent.chapters.isNotEmpty ? intent.chapters.first : '';
  final sc = buildWriteScaffold(
    store: store,
    tools: tools,
    book: book,
    instruction: instruction,
    chapterId: cid,
    scope: intent.isEdit ? (intent.where.isEmpty ? 'all' : intent.where) : '',
  );
  stdout.writeln('[preload] ${sc.digest.isEmpty ? "(空)" : sc.digest}');
  final before = store.readChapter(pid, cid).length;

  var steps = 0;
  final seq = <String>[];
  final sw = Stopwatch()..start();
  await for (final ev in Agent(store: store, llm: llm).run(
    bookId: pid,
    instruction: instruction,
    modelRef: 'jethub/buddy/deepseek-v4.1-flash',
    chapterId: cid,
    preload: sc.pack,
    toolNames: const {'write_chapter', 'read_chapter', 'update_plan'},
  )) {
    if (ev.type == 'thinking') steps++;
    if (ev.type == 'tool_call') seq.add('${ev.payload['name']}');
    if (ev.type == 'error') stdout.writeln('[error] ${ev.payload['message']}');
    if (ev.type == 'final') {
      stdout.writeln('[final] ${'${ev.payload['content']}'.split('\n').first}');
    }
  }
  llm.close();

  final after = store.readChapter(pid, cid).length;
  stdout.writeln('\n=== 结果 ===');
  stdout.writeln('模型往返   $steps 步');
  stdout.writeln('工具序列   ${seq.join(' → ')}');
  stdout.writeln('工具次数   ${seq.length}');
  stdout.writeln('墙钟       ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');
  stdout.writeln('正文       $before → $after 字');
}
