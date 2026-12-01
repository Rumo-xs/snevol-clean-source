/// 任务执行器：把一句话跑成正文，中间每一步都自检。
///
/// 与 Agent 的分工：Agent 处理「一句话改一段」的即时指令，这里处理
/// 「一句话写一本书」的长任务。区别不在模型，在**长度与可续性** ——
/// Agent 一轮最多 12 步 10 分钟，任务要跑几小时、跨天，必须每步落盘。
library;

import 'dart:convert';

import 'absorb.dart';
import 'builtin.dart';
import 'context.dart';
import 'decision_ledger.dart';
import 'knowledge.dart';
import 'llm.dart';
import 'models.dart';
import 'prefs_ledger.dart';
import 'plot_model.dart';
import 'prompt_store.dart';
import 'runtime.dart';
import 'selfcheck.dart';
import 'skills.dart';
import 'store_api.dart';
import 'stream_diag.dart';
import 'style.dart';
import 'task_tree.dart';

/// 一个节点最多生成几次（含首次）。
///
/// 2 次是有意的：第一次带完整上下文写，第二次把「上一版哪里不合格」原样喂回去。
/// 到第三次往往是上下文本身给错了，再烧 token 也只会得到另一个不合格的版本。
/// 宁可标红让人看，也不要用"重试到通过"制造假成功。
const int chapterAttempts = 2;

class TaskRunner {
  TaskRunner({required this.store, required this.llm, required this.prefs});

  final StoreApi store;
  final LlmClient llm;
  final PrefsLedger prefs;

  Stream<Map<String, Object?>> run(BookTask task,
      {required String modelRef, CancelToken? cancel}) async* {
    final tasks = TaskStore(store.root);
    task.phase = 'running';
    tasks.save(task);
    yield {'type': 'task', 'phase': 'running', 'id': task.id, 'goal': task.goal};

    while (true) {
      final node = task.nextNode();
      if (node == null) break;
      cancel?.throwIfCancelled();

      if (node.attempts >= chapterAttempts) {
        node.phase = 'failed';
        node.error = '重试次数用尽';
        tasks.save(task);
        yield {'type': 'node', 'phase': 'failed', 'node': node.id, 'title': node.title};
        continue;
      }

      node.phase = 'running';
      node.attempts++;
      node.startedAt = DateTime.now().millisecondsSinceEpoch;
      tasks.save(task);
      yield {
        'type': 'node',
        'phase': 'start',
        'node': node.id,
        'title': node.title,
        'kind': node.kind,
        'attempt': node.attempts,
        'done': task.doneCount,
        'total': task.nodes.length,
      };

      var ok = false;
      try {
        switch (node.kind) {
          case 'premise':
            await _premise(task, node, modelRef, cancel);
            ok = true;
          case 'cast':
            await _cast(task, node, modelRef, cancel);
            ok = true;
          case 'outline':
            await _outline(task, node, modelRef, cancel, tasks);
            ok = true;
          case 'chapter':
            ok = await _chapter(task, node, modelRef, cancel);
          default:
            node.error = '未知节点类型 ${node.kind}';
        }
      } catch (e) {
        node.error = '$e';
      }

      node.phase = ok ? 'done' : (node.attempts >= chapterAttempts ? 'failed' : 'pending');
      // 成功要清掉上次失败留下的原因，否则界面上会出现「done + 一堆错误」
      if (ok) node.error = '';
      node.endedAt = DateTime.now().millisecondsSinceEpoch;
      tasks.save(task);
      yield {
        'type': 'node',
        'phase': ok ? 'done' : 'error',
        'node': node.id,
        'title': node.title,
        'result': node.result,
        'error': node.error,
        'done': task.doneCount,
        'total': task.nodes.length,
      };
    }

    final failed = task.nodes.where((n) => n.givenUp).length;
    final left = task.nodes.where((n) => !n.done && !n.givenUp).length;
    task.phase = left > 0 ? 'awaiting' : (failed > 0 ? 'failed' : 'done');
    task.stop = failed > 0 ? '$failed 个节点失败' : '';
    tasks.save(task);
    // 固有知识库《任务日志》：一个长任务结束时落一行（几小时的活，不能只在界面上活着）。
    try {
      BuiltinKit(store).logTask(
        task.bookId,
        kind: '整卷任务',
        subject: task.goal,
        ok: task.phase == 'done',
        summary: '${task.doneCount}/${task.nodes.length} 节点'
            '${failed > 0 ? '，$failed 个失败' : ''}${task.stop.isNotEmpty ? '：${task.stop}' : ''}',
        inTokens: task.inTokens,
        outTokens: task.outTokens,
      );
    } catch (_) {}
    yield {
      'type': 'done',
      'phase': task.phase,
      'done': task.doneCount,
      'total': task.nodes.length,
      'failed': failed,
      'in_tokens': task.inTokens,
      'out_tokens': task.outTokens,
    };
  }

  // ---------------------------------------------------------------- 节点

  Future<void> _premise(
      BookTask task, TaskNode node, String modelRef, CancelToken? cancel) async {
    final book = _book(task);
    final text = await _gen(
      modelRef,
      PromptStore.instance.fill('usr.auto.premise', {'goal': task.goal}),
      purpose: 'task.premise',
      bookId: book.id,
      cancel: cancel,
    );
    if (text.isEmpty) throw StateError('前提生成为空');
    book.premise = text;
    book.logline = book.logline.isEmpty ? text.length > 200 ? text.substring(0, 200) : text : book.logline;
    store.save(book);
    node.result = '前提 ${text.length} 字';
  }

  Future<void> _cast(
      BookTask task, TaskNode node, String modelRef, CancelToken? cancel) async {
    final book = _book(task);
    final raw = await _gen(
      modelRef,
      PromptStore.instance
          .fill('usr.auto.cast', {'premise': book.premise}),
      // 思考型模型光思维链就吃掉几千 token；给 3200 时 JSON 会被截断在
      // 第一个人物中间，一个都救不回来（真机踩过：0 个人物 → 大纲没有 pov → 全链塌）
      purpose: 'task.cast',
      bookId: book.id,
      cancel: cancel,
    );
    final rows = _jsonList(raw);
    if (rows.isEmpty) {
      throw StateError('人物解析失败：${raw.length} 字里没有可用的 JSON 对象。'
          '原文前 160 字：${raw.length > 160 ? raw.substring(0, 160) : raw}');
    }

    final existing = book.characters.map((c) => c.name).toSet();
    var added = 0;
    for (final r in rows) {
      final name = '${r['name'] ?? ''}'.trim();
      if (name.isEmpty || existing.contains(name)) continue;
      book.characters.add(Character(
        id: 'c${book.characters.length + 1}',
        name: name,
        role: '${r['role'] ?? ''}'.trim(),
        identity: '${r['identity'] ?? ''}'.trim(),
        want: '${r['want'] ?? ''}'.trim(),
        need: '${r['need'] ?? ''}'.trim(),
        flaw: '${r['flaw'] ?? ''}'.trim(),
        wound: '${r['wound'] ?? ''}'.trim(),
        speech: '${r['speech'] ?? ''}'.trim(),
        desc: '${r['identity'] ?? ''}'.trim(),
      ));
      added++;
    }
    if (added == 0) throw StateError('人物全部被跳过（重名或空）');
    store.save(book);
    final withWant = book.characters.where((c) => c.want.isNotEmpty).length;
    node.result = '新增 $added 个人物（$withWant 个带欲望）';
  }

  Future<void> _outline(BookTask task, TaskNode node, String modelRef,
      CancelToken? cancel, TaskStore tasks) async {
    final book = _book(task);
    final chapterNodes = task.nodes.where((n) => n.kind == 'chapter').toList();
    final n = chapterNodes.length;
    final cast = book.characters.map((c) => '${c.name}（${c.role}）').join('、');

    // **有剧情程式就用程式，不再让模型现拍一遍。**
    //
    // `usr.auto.outline` 要的是「这一章要推进什么 + 3-4 条发生的事」，而
    // 「发生的事」这个措辞本身就把戏剧结构过滤掉了：交回来的是一串孤立事件，
    // 每一条都成立，合起来没有落差 —— 那就是"平淡如水"的产线。
    // 程式层已经把因果链（落差/误判/引爆/兑现/代价/见证/收益/钩子）推完了，
    // 这里只做一件事：把它按章落到 beats 上，**不再多花一次调用去重新想**。
    final program = PlotStore(store.root).load(book.id);
    final usePlot = program != null && program.chapters.isNotEmpty;

    List<Map<String, Object?>> rows = const [];
    if (!usePlot) {
      final raw = await _gen(
        modelRef,
        PromptStore.instance.fill('usr.auto.outline', {
          'premise': book.premise,
          'cast': cast,
          'count': '$n',
        }),
        purpose: 'task.outline',
        bookId: book.id,
        cancel: cancel,
      );
      rows = _jsonList(raw);
      if (rows.length < n) {
        throw StateError('大纲只给了 ${rows.length} 章，需要 $n 章。'
            '原文前 160 字：${raw.length > 160 ? raw.substring(0, 160) : raw}');
      }
    }

    var fromPlot = 0;
    for (var i = 0; i < n; i++) {
      final pc = usePlot ? program.chapterAt(i + 1) : null;
      if (pc != null) fromPlot++;
      final spec = <String, Object?>{
        if (pc != null) ...{
          'title': pc.title,
          'goal': pc.purpose,
          'beats': pc.beats.map((b) => b.tagged).toList(),
        } else if (i < rows.length)
          ...rows[i],
      };
      final cn = chapterNodes[i];
      final title = '${spec['title'] ?? ''}'.trim().isEmpty
          ? '第 ${i + 1} 章'
          : '${spec['title']}'.trim();

      Chapter ch;
      final existing = book.chapters.where((c) => c.id == cn.chapterId).toList();
      if (existing.isNotEmpty) {
        ch = existing.first;
        ch.title = title;
      } else {
        ch = store.addChapter(book.id, title);
        cn.chapterId = ch.id;
      }
      // 重新读一次：addChapter 之后内存里的 book 可能已经不是最新
      final fresh = _book(task);
      final target = fresh.chapter(ch.id) ?? ch;
      target.title = title;
      final povName = '${spec['pov'] ?? ''}'.trim();
      final pov = fresh.characters.where((c) => c.name == povName).toList();
      if (pov.isNotEmpty) target.pov = pov.first.id;
      target.cast = [
        for (final nm in (spec['cast'] as List?) ?? const [])
          for (final c in fresh.characters)
            if (c.name == '${nm}'.trim()) c.id
      ];
      target.beats = [for (final b in (spec['beats'] as List?) ?? const []) '${b}'.trim()];
      final debt = '${spec['debt'] ?? ''}'.trim();
      if (debt.isNotEmpty) target.debts = [debt];
      store.setSummary(book.id, target.id, '${spec['goal'] ?? ''}'.trim());
      store.save(fresh);
    }
    tasks.save(task);
    node.result = usePlot
        ? '大纲 $n 章（剧情程式）'
            '${fromPlot < n ? ' · 第 ${fromPlot + 1}-$n 章程式没覆盖，章纲为空' : ''}'
        : '大纲 $n 章';
  }

  Future<bool> _chapter(BookTask task, TaskNode node, String modelRef,
      CancelToken? cancel) async {
    final book = _book(task);
    final ch = book.chapter(node.chapterId);
    if (ch == null) throw StateError('找不到章节 ${node.chapterId}');

    final prev = _prevTail(book, ch);
    var instruction = _planText(ch, book);
    // 上一次没过，就把「哪里不合格」原样带进去。不带的话它只会换个说法再犯一遍。
    if (node.error.isNotEmpty) {
      instruction += '\n\n【上一版不合格，这一版必须改掉】\n${node.error}';
    }
    final rules = prefs.hardRulesFor(book.id, chapterId: ch.id, volume: ch.volume);
    final hits = KnowledgeBase(store).search(book.id, instruction, limit: 4);
    // 文风锚点从**已有的正文**里统计，不是从提示词里编 —— 写第 2 章时锚的是第 1 章的手感。
    // 样本不足 12 句时 promptBlock() 返回空串，这里不用特判。
    final style = analyzeBook(store, book);

    final pack = assemble(book, task: 'write', instruction: instruction,
        chapterId: ch.id, previousTail: prev,
        knowledge: [for (final h in hits) '〔${h.label}〕${h.snippet}'],
        skills: SkillStore(store).systemAddon(book.id),
        hardRules: rules,
        styleAnchor: style.promptBlock());
    final text = await _gen(
      modelRef,
      PromptStore.instance.fill('usr.auto.chapter', {
        'context': '${pack.system}\n\n${pack.userText}',
        'min_chars': '2000',
      }),
      purpose: 'task.chapter',
      bookId: book.id,
      cancel: cancel,
      // 第一次偏热拿语感，第二次降下来收敛到要求上
      temperature: 0.9 - (node.attempts - 1) * 0.15,
    );
    final draft = text.trim();
    final report = auditDraft(book, ch, draft, prevTail: prev);

    if (report.blocking) {
      node.error = report.lines.join('\n');
      return false;
    }

    store.writeChapter(book.id, ch.id, draft);
    // 记忆回落：摘要 + 事实 + 角色状态一次抽完。
    // 摘要必须**同步等** —— 下一章的上下文要用它；事实/状态晚一点无所谓。
    try {
      await Absorber(store: store, llm: llm)
          .absorb(book.id, ch.id, modelRef: modelRef);
    } catch (_) {
      // 回落失败不该让这一章作废，退回头段兜底
      final first = draft.split(RegExp(r'\n\s*\n')).first.trim();
      store.setSummary(book.id, ch.id,
          first.length > 80 ? first.substring(0, 80) : first);
    }
    node.result = '${countChars(draft)} 字'
        '${report.passed ? '' : '（${report.items.length} 条提示）'}';
    node.error = '';
    DecisionLog(store.root).add(
      book.id,
      goal: '写${ch.display}',
      outcome: report.passed
          ? '通过自检，${countChars(draft)} 字'
          : '通过硬判据，${countChars(draft)} 字；提示：${report.lines.join('；')}',
      actions: ['write_chapter ${ch.id}'],
      refs: [ch.id, ...ch.cast],
      model: modelRef,
    );
    return true;
  }

  // ---------------------------------------------------------------- 工具

  Future<String> _gen(
    String modelRef,
    String prompt, {
    String purpose = 'task',
    String bookId = '',
    CancelToken? cancel,
    double temperature = 0.7,
  }) async {
    final buf = StringBuffer();
    String finish = '';
    StreamDiag? diag;
    await for (final d in llm.stream(
      modelRef: modelRef,
      messages: [
        {'role': 'user', 'content': prompt}
      ],
      temperature: temperature,
      purpose: purpose,
      bookId: bookId,
      cancel: cancel,
    )) {
      if (d.text.isNotEmpty) buf.write(d.text);
      if (d.reply != null) {
        finish = d.reply!.finish;
        diag = d.reply!.diag;
      }
      if (d.error != null) throw StateError(d.error!.message);
    }
    final text = buf.toString().trim();
    // **截断在这里必须是失败，不能是「短一点的成功」。**
    //
    // 这一层原来只判断 `d.error`，于是 `finish_reason=length` 的章节会带着
    // 半句话进 `auditDraft` —— 而自检只量长度与硬判据，半截稿常常能过。
    // 大纲更危险：`_jsonList` 一边容忍「最后一个对象是残的」，一边让
    // 「少了几章」的大纲继续生成，最后表现为「书只写了一半」。
    //
    // `soft_cut` 不抛：它是文本层启发式，误报会白白重写一整章。
    // 那种情况留给 auditDraft 与 Agent 侧的显式标注。
    final cut = diag?.cutReason(text) ?? '';
    if (cut == 'max_tokens' || cut == 'eof_no_done' || cut == 'empty') {
      throw StateError('模型输出不完整（$cut，${text.length} 字，'
          'finish=${finish.isEmpty ? '无' : finish}）—— 本步作废，重试');
    }
    return text;
  }

  /// 摘要 / 事实 / 状态现在由 [Absorber] 统一抽（一次调用出三样），
  /// 这里不再单独实现 —— 两条路各写一份 prompt 迟早给出不同的摘要。


  Project _book(BookTask task) {
    final b = store.get(task.bookId);
    if (b == null) throw StateError('书不存在：${task.bookId}');
    return b;
  }

  String _prevTail(Project book, Chapter ch) {
    final ordered = book.ordered();
    final i = ordered.indexWhere((c) => c.id == ch.id);
    if (i <= 0) return '';
    final prev = ordered[i - 1];
    final text = store.readChapter(book.id, prev.id);
    if (text.trim().isEmpty) return '';
    return text.length > 800 ? text.substring(text.length - 800) : text;
  }

  String _planText(Chapter ch, Project book) {
    final pov = book.characters.where((c) => c.id == ch.pov).toList();
    final cast = book.characters.where((c) => ch.cast.contains(c.id)).map((c) => c.name);
    final buf = StringBuffer('写这一章：${ch.display}');
    if (ch.summary.isNotEmpty) buf.write('\n本章要推进：${ch.summary}');
    if (pov.isNotEmpty) buf.write('\n视角：${pov.first.name}');
    if (cast.isNotEmpty) buf.write('\n在场：${cast.join('、')}');
    if (ch.beats.isNotEmpty) {
      buf.write('\n必须写到的节拍：');
      for (final b in ch.beats) {
        buf.write('\n- $b');
      }
    }
    if (ch.debts.isNotEmpty) buf.write('\n本章要落的伏笔：${ch.debts.join('、')}');
    return buf.toString();
  }

  /// 从模型输出里抠 JSON 数组。模型经常裹一层 ```json、前面写两句客套话，
  /// 或者被 max_tokens 截断在最后一个对象中间 —— 三种都要能救。
  List<Map<String, Object?>> _jsonList(String raw) {
    var s = raw.trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(s);
    if (fence != null) s = fence.group(1)!.trim();

    final whole = _tryList(s);
    if (whole.isNotEmpty) return whole;

    // 兜底：扫出所有平衡的 {...}。截断时最后一个对象是残的，直接丢掉，前面几个照样能用。
    final out = <Map<String, Object?>>[];
    var depth = 0;
    var start = -1;
    var inStr = false;
    var esc = false;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (inStr) {
        if (esc) {
          esc = false;
        } else if (c == r'\') {
          esc = true;
        } else if (c == '"') {
          inStr = false;
        }
        continue;
      }
      if (c == '"') {
        inStr = true;
        continue;
      }
      if (c == '{') {
        if (depth == 0) start = i;
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0 && start >= 0) {
          out.addAll(_tryList('[${s.substring(start, i + 1)}]'));
          start = -1;
        }
        if (depth < 0) depth = 0;
      }
    }
    return out;
  }

  List<Map<String, Object?>> _tryList(String s) {
    try {
      final v = jsonDecode(s);
      if (v is List) {
        return [
          for (final e in v)
            if (e is Map) e.map((k, x) => MapEntry('$k', x))
        ];
      }
    } catch (_) {
      // 交给调用方报「解析失败」
    }
    return const [];
  }
}
