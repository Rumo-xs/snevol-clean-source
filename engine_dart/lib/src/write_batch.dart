/// 批量写章流水线：**一次指令写 N 章，全程不进 agent 工具循环**。
///
/// 为什么必须有这一层（2026-11-20 的实测）：
/// 「写1-5章正文，每章3000字」被意图层判成 chat（那时还没有 write_batch），
/// 落进 agent 循环跑了 **147 步 / 806 万输入 token / 两次重复执行**。
/// 逐章拆开看，每章只做两件事：读前文、写正文 —— 而这两件 `WritePipeline`
/// 一件都不需要模型用工具去做。所以这里把 N 章摊成 N 次流水线调用，
/// 每次 1 步（分段时多几步），总步数 5–15 而不是 147。
///
/// **幂等是这一层的硬语义**：目标章已有正文就跳过，不追加、不重写。
/// 用户说「写1-5章」而第 1、2 章已经有稿，他要的是把没写写完，
/// 不是把已有的两章再抄一遍。要重写必须明说「重写第X章」——
/// 那会被意图层判成 edit，走单章路径。
///
/// 串行而非并发：`agent.dart` 的 `write_chapters` 已经实测过，
/// opencode Go 套餐对并发排队（3 并发首包 3.7/33.4/85.1 秒，比串行还慢）。
/// 串行还能每写完一章就播报，用户看得见进度 —— 这正是上次
/// 「跑了 64 分钟没动静，用户又发了一遍」的根因。
library;

import 'agent.dart' show AgentEvent;
import 'llm.dart';
import 'runtime.dart' show CancelToken;
import 'store_api.dart';
import 'tools.dart' show Tools;
import 'write_pipeline.dart';
import 'write_router.dart';

class WriteBatch {
  WriteBatch({
    required this.store,
    required this.llm,
    required this.tools,
  });

  final StoreApi store;
  final LlmClient llm;
  final Tools tools;

  /// 跑一批。`numbers` 是 1 起的章号，可跳号、可乱序（内部按书内顺序排）。
  Stream<AgentEvent> run({
    required String bookId,
    required String instruction,
    required List<int> numbers,
    required int targetChars,
    String mode = 'fill',
    String goal = '',
    String planSummary = '',
    String modelRef = '',
    CancelToken? cancel,
  }) async* {
    final book = store.get(bookId);
    if (book == null) {
      yield AgentEvent('error', {'message': '项目不存在：$bookId'});
      return;
    }
    if (numbers.isEmpty) {
      yield AgentEvent('error', {'message': '批量写章没给出章号'});
      return;
    }

    // 按书内顺序，不按模型给的顺序 —— 模型写「1、3、2」时不能先写 3 再回头写 2，
    // 因为每章要靠上一章结尾接住。
    final ordered = <int>{...numbers}.toList()..sort();
    final written = <String>[];
    final skipped = <String>[];
    final failed = <String>[];

    final rewriting = mode == 'rewrite';
    yield AgentEvent('route', {
      'hint': '批量${rewriting ? '重写' : '写章'} ${ordered.first}-${ordered.last}'
          '（共 ${ordered.length} 章） · 每章约 $targetChars 字'
          '${rewriting ? ' · 覆盖已有正文' : ' · 已有正文跳过'}'
          '${goal.isNotEmpty ? ' · 要求：${goal.length > 60 ? '${goal.substring(0, 60)}…' : goal}' : ''}',
    });

    for (final n in ordered) {
      if (cancel?.isCancelled ?? false) break;
      final cid = chapterIdForNumber(store, bookId, n);
      final fresh = store.get(bookId);
      final ch = fresh?.chapter(cid);
      final existing = store.readChapter(bookId, cid);

      // **fill / rewrite 的分岔由 agent 的理解决定**（见 WritePlan.mode）：
      // - fill：已有正文跳过（补空章，防重复烧钱）
      // - rewrite：用户明说「重新写」，已有正文也必须覆盖
      // 以前这里无条件跳过，用户说了「重新写1-5章」却只写了空章 ——
      // 那不是省 token，是没按要求做。
      if (existing.trim().isNotEmpty && !rewriting) {
        skipped.add('$cid（已有 ${existing.length} 字）');
        yield AgentEvent('sub_note', {
          'agent': 'drafter',
          'content': '$cid 已有正文 ${existing.length} 字，跳过（fill 模式）。'
              '要重写请说「重新写」。',
        });
        continue;
      }
      if (existing.trim().isNotEmpty && rewriting) {
        // 先清空旧稿：WritePipeline 对空章走"新建"，对非空章走 append。
        // 不清空就会变成"旧稿后面接一版新的"，不是重写。
        store.writeChapter(bookId, cid, '');
        yield AgentEvent('sub_note', {
          'agent': 'drafter',
          'content': '$cid 旧稿 ${existing.length} 字已清空，按新要求重写。',
        });
      }

      yield AgentEvent('sub_note', {
        'agent': 'drafter',
        'content': '开始写 ${ch?.display ?? cid}（第 ${written.length + 1}/${ordered.length} 章）',
      });

      // 每次都重读书：前面章节落库后，目录与摘要都变了。
      // 这里只读元数据（内存级），不读正文。
      // **用户原话 + goal 必须完整落到 brief**：写手只看得到这里，
      // 之前只传了 instruction 的一句话摘要，风格要求全丢了。
      final brief = [
        instruction,
        if (goal.isNotEmpty && !instruction.contains(goal)) '用户要求：$goal',
        if (rewriting) '这是重写：不要沿用上一版的句子和节奏，按上面的要求重新落笔。',
      ].join('\n');
      final one = WriteIntent(
        'write',
        chapters: [cid],
        targetChars: targetChars,
        chapterNumber: n,
        goal: goal,
        why: '批量${rewriting ? '重写' : '写'}第 $n 章 · $brief',
      );
      var ok = false;
      try {
        await for (final ev in WritePipeline(
          store: store,
          llm: llm,
          tools: tools,
        ).run(
          bookId: bookId,
          instruction: brief,
          intent: one,
          modelRef: modelRef,
          chapterId: cid,
          cancel: cancel,
        )) {
          ok = ok || ev.type == 'delegate_done';
          yield ev;
        }
      } catch (e) {
        failed.add('$cid：$e');
        yield AgentEvent('error', {'message': '$cid 写失败：$e'});
        continue;
      }
      if (ok) {
        written.add(cid);
      } else {
        // 没出 delegate_done 就是没落库。宁可报出来，不能算成功。
        failed.add('$cid：流水线没产出正文');
      }
      yield AgentEvent('sub_note', {
        'agent': 'drafter',
        'content': '批量进度：完成 ${written.length} / 跳过 ${skipped.length} / '
            '失败 ${failed.length}（共 ${ordered.length} 章）',
      });
    }

    final summary = [
      '批量写章结束：写 ${written.length} 章${written.isEmpty ? '' : '（${written.join('、')}）'}',
      if (skipped.isNotEmpty) '跳过 ${skipped.length} 章（已有正文）：${skipped.join('、')}',
      if (failed.isNotEmpty) '失败 ${failed.length} 章：${failed.join('；')}',
      '每章都由写作流水线独立落库，全程未进入 agent 工具循环。',
    ].join('\n');
    // **字段必须和 agent / write_pipeline 一致**：它们用 `content`，
    // 这里以前写 `text`，结果台账和面板拿到的是空结论（2026-11-20）。
    yield AgentEvent('final', {
      'content': '<answer>\n$summary\n</answer>',
      'steps': written.length,
      'tool_calls': 0,
    });
  }
}
