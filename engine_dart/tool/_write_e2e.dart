// 端到端：真模型跑一次「写一章」，数它到底走了几步。
//
// 判据不是"看起来快"，是三样硬东西：
//   1. 事件序列里 `thinking` 出现了几次（= 几次模型往返）
//   2. 工具调用有没有发生（流水线里应该是 0）
//   3. 正文有没有真的落盘
//
// 跑法：dart run tool/_write_e2e.dart "../.runtime/write-e2e" "写第三章，8000字"
import 'dart:io';

import '../lib/src/agent.dart' show AgentEvent;
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';
import '../lib/src/tools.dart';
import '../lib/src/write_pipeline.dart';
import '../lib/src/write_plan.dart';

Future<void> main(List<String> args) async {
  final home = Directory(args.isEmpty ? '../.runtime/write-e2e' : args.first)
      .absolute
      .path;
  Paths.homeOverride = home;
  final instruction = args.length > 1 ? args[1] : '写第三章，8000字';
  final bookId = args.length > 2 ? args[2] : '6';

  final store = ProjectStoreV2(Paths.projects);  // 这本书是 v2（book.json）
  stdout.writeln('[e2e] home=${Paths.home}');
  stdout.writeln('[e2e] projects=${Paths.projects}');
  stdout.writeln('[e2e] book.json 存在=${File('${Paths.projects}/$bookId/book.json').existsSync()}');
  final book = store.get(bookId);
  if (book == null) {
    stderr.writeln('书 $bookId 不存在于 $home');
    exit(2);
  }
  stdout.writeln('[e2e] 书=${book.title} 章数=${book.chapters.length}');
  stdout.writeln('[e2e] 指令：$instruction');

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(
    registry: reg,
    usage: UsageLog('${Paths.data}/usage.jsonl'),
  );

  // 和生产同一条路：先让模型理解，再执行
  final sw0 = Stopwatch()..start();
  final plan = await planWrite(
    llm: llm,
    book: book,
    instruction: instruction,
    chapterId: '',
    modelRef: 'jethub/buddy/deepseek-v4.1-flash',
  );
  final intent = plan.toIntent();
  stdout.writeln('[e2e] 理解（${sw0.elapsedMilliseconds}ms）→ ${plan.action} · '
      '${plan.summary}');
  stdout.writeln('[e2e] 执行意图 → ${intent.kind} · ${intent.why} · '
      '章=${intent.chapters} · 字数=${intent.targetChars}');
  if (intent.isChat) {
    stdout.writeln('[e2e] 判成 chat，交回老 agent');
    return;
  }
  final pipe = WritePipeline(store: store, llm: llm, tools: Tools(store));

  var thinking = 0;
  var toolEvents = 0;
  var chars = 0;
  String finalText = '';
  String savedChapter = '';
  final sw = Stopwatch()..start();
  final types = <String>[];

  await for (final AgentEvent ev in pipe.run(
    bookId: bookId,
    instruction: instruction,
    intent: intent,
    planSummary: plan.summary,
    modelRef: 'jethub/buddy/deepseek-v4.1-flash',
  )) {
    types.add(ev.type);
    if (ev.type == 'thinking') {
      thinking++;
      stdout.writeln('[step] ${ev.payload}');
    }
    if (ev.type == 'context') {
      final parts = (ev.payload['parts'] as List?) ?? const [];
      stdout.writeln('[context] ${ev.payload['chars']} 字符 · '
          '${parts.map((p) => '${(p as Map)['name']}:${p['chars']}').join(', ')}');
    }
    if (ev.type == 'tool_call' || ev.type == 'tool_result') toolEvents++;
    if (ev.type == 'delta') chars += '${ev.payload['content']}'.length;
    if (ev.type == 'final') {
      finalText = '${ev.payload['content']}';
      savedChapter = '${ev.payload['chapter'] ?? ''}';
    }
    if (ev.type == 'error') stdout.writeln('[error] ${ev.payload['message']}');
  }
  llm.close();

  stdout.writeln('\n=== 结果 ===');
  stdout.writeln('模型往返步数   $thinking  ${thinking == 1 ? '✓' : ''}');
  // 工具事件现在是**故意**发的：面板要看得见「读了什么、改了什么」。
  // 它们跑在本地（毫秒级），不算模型往返 —— step_count 仍是 1。
  stdout.writeln('过程行事件     $toolEvents  ${toolEvents > 0 ? '✓ 面板可见' : '✗ 面板会空白'}');
  stdout.writeln('流式正文字数   $chars');
  stdout.writeln('墙钟           ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');
  stdout.writeln('事件序列       ${types.take(6).join(" → ")}'
      '${types.length > 6 ? " …(${types.length} 条)" : ""}');
  stdout.writeln('\n收尾：\n$finalText');

  // 落盘校验：不看返回值，直接读文件
  final after = store.get(bookId)!;
  final target = after.chapter(savedChapter) ?? after.chapters.last;
  final text = store.readChapter(bookId, target.id);
  stdout.writeln('\n落盘校验：${target.id} ${target.display} 共 ${text.length} 字'
      '${text.length > 500 ? ' ✓' : ' ✗ 太短'}');
  stdout.writeln('尾 120 字：${text.length > 120 ? text.substring(text.length - 120) : text}');
}
