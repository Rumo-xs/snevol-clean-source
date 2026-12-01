/// 写作流水线：**一个意图一次调用，不走工具循环**。
///
/// 旧的走法：模型自己去 read_knowledge（9 次）/ update_plan（5 次）/
/// read_chapter（2 次）…… 22 步里 17 步在找程序本来就知道的东西。
/// 这里把它们全部搬回程序：装好包，模型只负责写。
///
/// 步数：写新章 1 步、局部改 1 步、整章重写 1 步（撞预算续写则 2 步）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'agent.dart' show AgentEvent, AgentRuns, ChatStore;
import 'builtin.dart';
import 'context.dart';
import 'knowledge.dart';
import 'llm.dart';
import 'models.dart';
import 'paths.dart';
import 'plot_model.dart';
import 'prompt_store.dart';
import 'runtime.dart';
import 'skills.dart';
import 'store_api.dart';
import 'tools.dart';
import 'write_craft.dart';
import 'write_router.dart';

class WritePipeline {
  WritePipeline({required this.store, required this.llm, Tools? tools})
      : tools = tools ?? Tools(store);

  final StoreApi store;
  final LlmClient llm;
  final Tools tools;

  /// 一次写多少字。用户没说就用这个 —— 中文长篇一章的常见体量。
  static const int defaultChars = 8000;

  /// 局部改时，取原文多长一段交给模型改。
  static const int editWindow = 1200;

  Stream<AgentEvent> run({
    required String bookId,
    required String instruction,
    required WriteIntent intent,
    String planSummary = '',
    String modelRef = '',
    String chapterId = '',
    CancelToken? cancel,
  }) async* {
    final book = store.get(bookId);
    if (book == null) {
      yield AgentEvent('error', {'message': '项目不存在：$bookId'});
      return;
    }

    // ---- 1. 定目标章 ----
    var cid = intent.chapters.isNotEmpty
        ? intent.chapters.first
        : (chapterId.isNotEmpty ? chapterId : '');
    var existing = cid.isEmpty ? '' : store.readChapter(bookId, cid);
    var note = '';
    if (cid.isEmpty) {
      final title = _titleFrom(instruction);
      cid = store.addChapter(bookId, title).id;
      existing = '';
      // 用户说「写第五章」但书里只有两章：不静默补成第三章，要说出来
      final n = int.tryParse(RegExp(r'\d+').firstMatch(cid)?.group(0) ?? '');
      if (intent.chapterNumber > 0 && n != intent.chapterNumber) {
        note = '指令说的是第 ${intent.chapterNumber} 章，'
            '但新章编号只能是 $cid（中间还缺章）';
      }
    }
    final chapter = store.get(bookId)?.chapter(cid);
    // **剧情程式卡**：这一章在那条因果链上的位置（落差/误判/代价/见证/钩子）。
    // 只拼进给模型看的 brief，不参与知识检索 —— 一串因果描述当查询词是纯噪声。
    // 没有程式时返回空串，写作照常进行。
    //
    // 用**重新读的书**而不是顶上的 `book`：`cid` 可能是刚 addChapter 出来的，
    // 旧快照里没有它，按章号找位置会返回 -1，卡就静默丢了。
    final plotCard = plotCardFor(store.root, store.get(bookId) ?? book, cid);
    // 卡片和用户要求合成一段：两者都是「这一章要写什么」的输入，
    // 分开传会让 craft 模板的 {{instruction}} 只剩后半截。
    final brief = plotCard.isEmpty ? instruction : '$plotCard\n\n$instruction';
    // **改写时目标字数就是原文长度**。以前一律用 8000，
    // 结果 8000 字的章、12000 字的章都按同一个预算算，模型拿不到正确刻度。
    final targetChars = intent.targetChars > 0
        ? intent.targetChars
        : (intent.isEdit && existing.isNotEmpty ? existing.length : defaultChars);

    // **分段计划**：单次解码超过一段体量时，按 2000 字一刻度切开。
    // 改写不走分段 —— 改写是"在原文上换措辞"，切段会破坏整章的长度护栏。
    //
    // 这与 `docs/WRITE_PIPELINE.md` 第七节第 1 条（"一次调用写完一章，降步数优先"）
    // 是**冲突**的，冲突是有意的：那条决策的目标是步数，这条的目标是中后段质量。
    // 所以留了退回开关 `prefs.json` 的 `craft.segment_chars`：
    //   0    = 关闭分段，回到一次写完（老行为）
    //   2000 = 默认，按 2000 字一刻度
    final segChars = _craftSegmentChars();
    final beats = (intent.isEdit || segChars <= 0)
        ? const <Beat>[]
        : planBeats(targetChars, points: chapter?.beats ?? const [], seg: segChars);
    final segmented = beats.length > 1;

    // ---- 2. 装包（这一步替掉 17 次工具调用）----
    final prevTail = _prevTail(book, cid);
    final kb = KnowledgeBase(store);
    final hits = kb.search(bookId, instruction, limit: 4);
    final indexText = kb.indexBlock(bookId);
    final hardRules =
        tools.prefs.hardRulesFor(bookId, chapterId: cid, volume: chapter?.volume ?? 0);

    // 局部改只给要改的那一段，不给整章 —— 给整章它会顺手把别处也改了
    final (scope, oldText) = intent.isEdit
        ? _locate(existing, intent.where)
        : ('', '');
    final pack = assemble(
      book,
      task: 'write',
      instruction: brief,
      chapterId: cid,
      chapterText: intent.isEdit ? oldText : '',
      previousTail: prevTail,
      knowledge: [
        if (indexText.isNotEmpty) indexText,
        for (final h in hits) '〔${h.label}〕${h.snippet}',
      ],
      hardRules: hardRules,
      skills: SkillStore(store).systemAddon(bookId),
      // 分段模式下换掉任务 system：`sys.task.write` 是"一口气写完一章"的口吻，
      // 和"只写这一段、不要收尾"打架。craft 那份专门写给分段用。
      system: segmented ? PromptStore.instance.get('sys.craft.draft') : '',
      // **窗口必须和下面 _locate 取的长度一致**：assemble 默认只发 700 字，
      // 而替换按 1200 字算 —— 差的那 500 字会被静默吃掉（实测踩过）。
      //
      // 整章改写（where=all）时必须发**整章**：只发 1200 字却按整章替换，
      // 模型会把 8600 字的一章改写成 1900 字，然后整章被这段短文本顶掉 ——
      // 2026-11-17 就是这么把两章毁掉的。
      budget: intent.isEdit
          ? {
              ...defaultBudget,
              'current_tail': intent.where == 'all'
                  ? (existing.length > 0 ? existing.length + 200 : editWindow)
                  : editWindow,
            }
          : defaultBudget,
    );

    yield AgentEvent('context', {
      'chars': pack.system.length + pack.chars,
      'used': pack.tokens,
      'parts': [
        if (pack.system.isNotEmpty)
          {'name': '系统提示 + 任务', 'chars': pack.system.length},
        for (final b in pack.blocks) {'name': b.label, 'chars': b.text.length},
      ],
      'intent': intent.toJson(),
      'steps_planned': 1,
    });

    // **流水线也留运行日志**：不然事后无法分辨「没生效（还在跑老 agent）」
    // 与「判错了」。老 agent 的日志里工具一大串，流水线只有 t=route 一行。
    final runs = AgentRuns(store, bookId);
    final runId = runs.start(instruction);
    runs.add(runId, {'t': 'route', 'pipeline': 'write', 'intent': intent.toJson()});

    // **把「引擎替模型做的准备」逐条报出来。**
    //
    // 不报的话，面板上这一轮是空白的 —— 用户看不到在干什么，只看到最后
    // 「1 步」。而这些确实是发生了的步骤，只是它们跑在本地（毫秒级），
    // 不该被算成模型往返（step_count 仍然是 1）。
    final steps = <Map<String, Object?>>[];
    void record(String name, String label, String detail, int chars) {
      steps.add({
        'type': 'tool_result', 'name': name, 'label': label,
        'detail': detail, 'chars': chars, 'ok': true,
      });
    }

    yield AgentEvent('route', {
      'hint': planSummary.isNotEmpty
          ? planSummary
          : '${intent.kind} · ${intent.why}'
              '${intent.chapters.isEmpty ? '' : ' · ${intent.chapters.first}'}',
    });

    if (existing.isNotEmpty) {
      final whereCn = switch (scope) {
        'head' => '开头',
        'tail' => '结尾',
        'all' => '整章',
        _ => '续写',
      };
      yield AgentEvent('tool_call', {
        'name': 'read_chapter',
        'args': {'chapter_id': cid, 'scope': whereCn},
      });
      yield AgentEvent('tool_result', {
        'name': 'read_chapter',
        'chars': existing.length,
        'preview': '${chapter?.display ?? cid} · $whereCn ${existing.length} 字',
      });
      record('read_chapter', '正文已读入', '$whereCn ${existing.length} 字', existing.length);
    }

    if (prevTail.isNotEmpty || hardRules.isNotEmpty) {
      yield AgentEvent('tool_call', {
        'name': 'get_setting',
        'args': {'need': '上一章结尾 / 写作规矩'},
      });
      yield AgentEvent('tool_result', {
        'name': 'get_setting',
        'chars': prevTail.length + hardRules.join().length,
        'preview': '上一章结尾 ${prevTail.length} 字 · 写作规矩 ${hardRules.length} 条',
      });
      record('get_setting', '设定已读入',
          '上章结尾 ${prevTail.length} 字 / 规矩 ${hardRules.length} 条',
          prevTail.length + hardRules.join().length);
    }

    if (hits.isNotEmpty || indexText.isNotEmpty) {
      yield AgentEvent('tool_call', {
        'name': 'search_knowledge',
        'args': {'query': instruction.length > 40 ? instruction.substring(0, 40) : instruction},
      });
      yield AgentEvent('tool_result', {
        'name': 'search_knowledge',
        'chars': hits.fold<int>(0, (n, h) => n + h.snippet.length),
        'preview': hits.isEmpty
            ? '知识库无命中（索引 ${indexText.length} 字）'
            : '命中 ${hits.length} 段：${hits.map((h) => h.label).join(' / ')}',
      });
      record('search_knowledge', '知识库检索',
          hits.isEmpty ? '无命中' : '${hits.length} 段',
          hits.fold<int>(0, (n, h) => n + h.snippet.length));
    }

    // ---- 3. 生成 ----
    // 分段模式用 craft 的 system（它自己带"只写这一段"的口吻），
    // 单段模式沿用老的任务块 —— 短章一次写完比切两段更好。
    final sys = segmented
        ? pack.system
        : '${pack.system}\n\n${_taskBlock(intent, targetChars, cid, scope)}';
    final user = pack.userText;

    yield AgentEvent('thinking', {'step': 1});
    yield AgentEvent('tool_call', {
      'name': 'write_chapter',
      'args': {
        'chapter_id': cid,
        'mode': intent.isEdit ? 'replace' : 'append',
        'target_chars': targetChars,
        'steps': segmented ? beats.length : 1,
      },
    });
    yield AgentEvent('delegate_start', {
      'agent': 'drafter',
      'name': '正文',
      'task': '${chapter?.display ?? cid} · 约 $targetChars 字'
          '${segmented ? ' · ${beats.length} 段' : ''}',
    });
    final buf = StringBuffer();
    LlmReply? reply;
    // **正文写作模型**：设置页里单独配的 `agents.drafter`。
    // 以前这里直接用了主模型，用户配的 gemini 从来没被调用过（2026-11-18 反馈）。
    final drafter = _drafterRef();
    final draftModel = drafter.isEmpty ? modelRef : drafter;
    final watch = Stopwatch()..start();

    // 提前声明：失败收尾要引用它们，而声明必须在调用之前
    var extra = 0;

    /// 失败收尾：**必须落两本账**。以前 error 后直接 return，runs 里没有 done、
    /// 会话里没有这一轮 —— 用户看着正文一行行流出来，切个页面就全没了，
    /// 还以为发出去了。失败也是这一轮的结果，要留痕。
    void recordFail(String msg, {int chars = 0}) {
      try {
        runs.add(runId, {
          't': 'done', 'stop': msg, 'error': msg, 'steps': 1 + extra,
          'tool_calls': 0, 'elapsed_ms': watch.elapsedMilliseconds,
          'chars': chars, 'result': msg,
        });
        runs.finish(runId, msg);
      } catch (_) {}
      try {
        final now = DateTime.now().millisecondsSinceEpoch;
        ChatStore(store).append(bookId, {
          'id': 't$now', 'ts': now / 1000.0,
          'instruction': instruction, 'answer': '', 'error': msg, 'stop': '',
          'model': modelRef, 'steps': steps, 'step_count': 1 + extra,
          'elapsed_ms': watch.elapsedMilliseconds, 'run_id': 0,
          'input_tokens': reply?.usage.input ?? 0,
          'output_tokens': reply?.usage.output ?? 0,
          'cached_tokens': reply?.usage.cached ?? 0,
        });
      } catch (_) {}
      try {
        BuiltinKit(store).logTask(bookId,
            kind: '整章写作', subject: instruction, ok: false, summary: msg,
            model: modelRef, elapsedMs: watch.elapsedMilliseconds, chapter: chapterId);
      } catch (_) {}
    }

    yield AgentEvent('sub_note', {
      'agent': 'drafter',
      'content': '正文模型：${draftModel.isEmpty ? '(默认)' : draftModel}'
          '${drafter.isEmpty ? '（未单独配置，跟随主模型）' : ''}',
    });
    if (segmented) {
      // 分段：每段 2000 字，段间只传上一段最后 800 字真实原文。
      // 用 stream 桥接把 craft 的事件原样转出去 —— 前端看到的还是同一个 drafter。
      final ctrl = StreamController<AgentEvent>();
      final done = draftByBeats(
        llm: llm,
        prompts: PromptStore.instance,
        modelRef: draftModel,
        system: sys,
        beats: beats,
        chapter: chapter?.display ?? cid,
        goal: chapter?.summary ?? '',
        blocks: {
          for (final b in pack.blocks) b.key: b.text,
        },
        instruction: brief,
        // 文风锚点已经在 pack.system 里（assemble 拼进去了），这里不再重复注入
        style: '',
        prevText: prevTail,
        bookId: bookId,
        cancel: cancel,
        emit: (ev, data) => ctrl.add(AgentEvent(ev, data)),
      ).whenComplete(ctrl.close);
      await for (final e in ctrl.stream) {
        yield e;
      }
      final res = await done;
      buf.write(res.text);
      reply = res.reply;
      extra = beats.length > 0 ? beats.length - 1 : 0;
      // craft 内部出错时已经把 error 事件发出去了，这里只判断有没有正文
      if (res.text.trim().isEmpty) {
        const why = '分段生成没有产出正文（或被内容过滤）';
        recordFail(why);
        yield AgentEvent('error', {'message': why});
        return;
      }
    } else {
      await for (final d in llm.stream(
        modelRef: draftModel,
        messages: [
          {'role': 'system', 'content': sys},
          {'role': 'user', 'content': user},
        ],
        caps: const ['chat', 'long_form'],
        // 思考和正文共享这个预算。给少了正文会被挤成 0 字（实测踩过）。
        maxTokens: targetChars * 2 + 16000,
        temperature: 0.85,
        purpose: intent.isEdit ? 'write.edit' : 'write.pipeline',
        bookId: bookId,
        cancel: cancel,
      )) {
        if (d.text.isNotEmpty) {
          buf.write(d.text);
          // **不发明文 delta**：那会把整章灌进答案卡片。
          // 走子代理那条流，前端会用带滚动的折叠框显示（和委派时一致）。
          yield AgentEvent('sub_delta', {'agent': 'drafter', 'content': d.text});
        }
        if (d.reply != null) reply = d.reply;
        if (d.error != null) {
          yield AgentEvent('error', {'message': d.error!.message});
          return;
        }
      }
    }

    var text = _clean(buf.toString());
    if (text.isEmpty) {
      const why = '模型没有产出正文（或被内容过滤）';
      recordFail(why);
      yield AgentEvent('error', {'message': why});
      return;
    }

    // ---- 4. 撞预算：只续尾巴，不重写整章（多 1 步）----
    if (reply?.finish == 'length' && text.length < targetChars * 0.7) {
      extra += 1;
      yield AgentEvent('thinking', {'step': 2});
      final more = StringBuffer();
      await for (final d in llm.stream(
        modelRef: modelRef,
        messages: [
          {'role': 'system', 'content': sys},
          {'role': 'user', 'content': user},
          {'role': 'assistant', 'content': text},
          {
            'role': 'user',
            'content': '接着上面最后一句往下写，不要重复已写内容，不要总结，'
                '再写 ${targetChars - text.length} 字左右。只输出续写的正文。'
          },
        ],
        caps: const ['chat', 'long_form'],
        maxTokens: (targetChars - text.length) * 2 + 8000,
        temperature: 0.85,
        purpose: 'write.continue',
        bookId: bookId,
        cancel: cancel,
      )) {
        if (d.text.isNotEmpty) {
          more.write(d.text);
          yield AgentEvent('sub_delta', {'agent': 'drafter', 'content': d.text});
        }
        if (d.error != null) break;
      }
      text = '$text\n\n${_clean(more.toString())}';
    }

    // ---- 4.5 二次润色：生成和"洗 AI 味"是两件事，不能挤在一次调用里 ----
    // 只对"新写的正文"做。改写本身就是在改措辞，再润一遍等于改两次。
    // 长度护栏在 craft.polish 内部（±8%），跑偏就直接弃用，绝不拿它顶掉原文。
    var polishNote = '';
    if (!intent.isEdit && text.length >= 800) {
      yield AgentEvent('sub_note', {
        'agent': 'drafter',
        'content': '润色：只改措辞和节奏，不加任何内容',
      });
      final polished = await polish(
        llm: llm,
        prompts: PromptStore.instance,
        modelRef: draftModel,
        text: text,
        bookId: bookId,
        cancel: cancel,
      );
      if (polished != null && polished.trim() != text.trim()) {
        final cleaned = _clean(polished);
        if (cleaned.isNotEmpty) {
          // 缩字要报出来：删的是 AI 腔，但用户有权知道这章比模型初稿短了多少
          final cut = text.length - cleaned.length;
          polishNote = cut > text.length * 0.1
              ? '润色 ${text.length}→${cleaned.length} 字（删 $cut 字 AI 腔，未加内容）'
              : '润色 ${text.length}→${cleaned.length} 字';
          text = cleaned;
          extra += 1;
        }
      } else {
        // 没润成要留痕：否则事后分不清"没跑"和"跑了但被护栏挡住"
        polishNote = '润色未采用（长度跑偏或空返回），保留原稿';
      }
    }

    // ---- 5. 校验 + 落库 ----
    final warn = _checks(text, intent.isEdit ? 0 : targetChars);
    final String saved;
    if (intent.isEdit && oldText.isNotEmpty) {
      // **长度护栏**：改写只该换措辞，不该改变体量。
      // 2026-11-17 那次的教训 —— 上下文只发了前 1200 字，模型把 8600 字的一章
      // 缩成 1900 字，然后整章被它顶掉，正文直接没了。宁可报错不写，也不能写坏。
      // 基准：用户点名了字数就以它为准（他要压到 3000，就不该拿原文 3884 当尺子），
      // 没点名才按原文长度判「改写没改变体量」。
      final asked = intent.targetChars > 0;
      final base = asked ? intent.targetChars : oldText.length;
      final ratio = text.length / base;
      final lo = asked ? 0.8 : (intent.where == 'all' ? 0.8 : 0.5);
      final hi = asked ? 1.3 : (intent.where == 'all' ? 1.5 : 2.2);
      if (ratio < lo || ratio > hi) {
        recordFail('改写长度超出范围（${text.length}/${oldText.length} 字），已放弃写入',
            chars: text.length);
        yield AgentEvent('error', {
          'message': '改写结果 ${text.length} 字，基准 ${asked ? "用户要求" : "原文"} $base 字'
              '（${(ratio * 100).round()}%），超出允许范围 '
              '${(lo * 100).round()}%–${(hi * 100).round()}%。'
              '**原文未改动**。多半是这次只改了一段却当成整章、或者模型压缩了情节。'
        });
        return;
      }
      final idx = existing.indexOf(oldText);
      if (idx < 0 || existing.indexOf(oldText, idx + 1) >= 0) {
        const why = '替换片段在原文里不唯一（或找不到），已放弃写入，避免改错位置';
        recordFail(why, chars: text.length);
        yield AgentEvent('error', {'message': why});
        return;
      }
      saved = existing.replaceFirst(oldText, text);
    } else if (intent.isEdit || existing.trim().isEmpty) {
      saved = text;
    } else {
      saved = '${existing.trimRight()}\n\n$text';
    }
    store.writeChapter(bookId, cid, saved);

    // 落库回执：面板上那一行「已写入正文」就是它
    final savedNote = intent.isEdit
        ? '${chapter?.display ?? cid} 已改写 ${text.length} 字，整章 ${saved.length} 字'
        : (existing.trim().isEmpty
            ? '${chapter?.display ?? cid} 已写入 ${text.length} 字'
            : '${chapter?.display ?? cid} 已续写 ${text.length} 字，整章 ${saved.length} 字');
    yield AgentEvent('tool_result', {
      'name': 'write_chapter',
      'chars': saved.length,
      'preview': savedNote,
    });
    record('write_chapter', intent.isEdit ? '已改写正文' : '已写入正文',
        savedNote, saved.length);
    yield AgentEvent('delegate_done', {
      'agent': 'drafter',
      'name': '正文',
      'chars': text.length,
      'preview': savedNote,
      'steps': 1 + extra,
      'elapsed_ms': watch.elapsedMilliseconds,
    });

    final secs = (watch.elapsedMilliseconds / 1000).toStringAsFixed(1);
    try {
      runs.add(runId, {
        't': 'done',
        'stop': '',
        'steps': 1 + extra,
        'tool_calls': 0,
        'elapsed_ms': watch.elapsedMilliseconds,
        'chars': text.length,
        'chapter': cid,
        'usage': reply?.usage.toJson(),
      });
      runs.finish(runId, text);
    } catch (_) {
      // 记账失败不该影响交付
    }
    final answerText = [
      '${chapter?.display ?? cid}：写入 ${saved.length} 字'
          '${intent.isEdit ? '（改动 ${text.length} 字）' : '（本次新增 ${text.length} 字）'}',
      '步数 ${1 + extra} · 用时 ${secs}s · 正文模型 ${draftModel.isEmpty ? "(默认)" : draftModel}',
      '意图 ${intent.kind}（${intent.why}）',
      if (segmented) '工艺 ${beats.length} 段生成',
      if (polishNote.isNotEmpty) '润色 $polishNote',
      if (note.isNotEmpty) '⚠️ $note',
      if (warn.isNotEmpty) '⚠️ $warn',
    ].join('\n');

    // **会话记录必须写**：面板的历史那一栏读的是 chat/turns.jsonl，
    // 不写的话这一轮在面板上就是空白 —— 只有实时流能看到，刷新就没了。
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      ChatStore(store).append(bookId, {
        'id': 't$now',
        'ts': now / 1000.0,
        'instruction': instruction,
        'answer': answerText,
        'error': '',
        'stop': '',
        // 记**实际写正文的那个模型**（可能是设置里单配的 drafter）
        'model': draftModel,
        // **steps 必须是数组**：前端 `ChatTurn.fromJson` 按 List 读，
        // 这里以前写数字，于是流水线产出的轮次「执行过程」永远是空的，
        // 只剩一句结论 —— 用户切走再回来就不知道它做过什么（2026-11-20）。
        'steps': [
          ...steps,
          {
            'type': 'tool_result',
            'name': 'write_chapter',
            'label': '正文写入',
            'detail': '${chapter?.display ?? cid} · 新增 ${text.length} 字',
            'chars': text.length,
            'ok': true,
          },
          if (polishNote.isNotEmpty)
            {
              'type': 'sub_note',
              'name': 'drafter',
              'label': '润色',
              'detail': polishNote,
              'chars': 0,
              'ok': true,
            },
        ],
        // 步数是**模型往返数**，不是上面这些本地准备的行数
        'step_count': 1 + extra,
        'elapsed_ms': watch.elapsedMilliseconds,
        'run_id': 0,
        'input_tokens': reply?.usage.input ?? 0,
        'output_tokens': reply?.usage.output ?? 0,
        'cached_tokens': reply?.usage.cached ?? 0,
      });
    } catch (_) {
      // 会话写失败不该让这一轮凭空消失
    }

    try {
      BuiltinKit(store).logTask(bookId,
          kind: '整章写作',
          subject: instruction,
          ok: true,
          summary: answerText,
          model: draftModel,
          inTokens: reply?.usage.input ?? 0,
          outTokens: reply?.usage.output ?? 0,
          elapsedMs: watch.elapsedMilliseconds,
          chapter: cid);
    } catch (_) {}

    yield AgentEvent('final', {
      'content': answerText,
      'steps': 1 + extra,
      'chapter': cid,
      'chars_added': text.length,
      'elapsed_ms': watch.elapsedMilliseconds,
    });
  }

  // ---------------------------------------------------------------- 装包辅助

  String _prevTail(Project book, String cid) {
    final order = book.ordered();
    final i = order.indexWhere((c) => c.id == cid);
    if (i <= 0) return '';
    final prev = store.readChapter(book.id, order[i - 1].id);
    if (prev.isEmpty) return '';
    return prev.length <= 600 ? prev : prev.substring(prev.length - 600);
  }

  /// 局部改的落点：返回（范围标签, 要交给模型的原文片段）。
  ///
  /// 故意**回退到段落边界**：从句子中间切开，模型会把半句话续成一句新的，
  /// 拼回去就是病句。
  (String, String) _locate(String text, String where) {
    if (text.trim().isEmpty) return ('', '');
    final win = editWindow.clamp(0, text.length);
    if (where == 'tail') {
      var start = text.length - win;
      final nl = text.indexOf('\n\n', start);
      if (nl > 0 && nl < text.length - 200) start = nl + 2;
      return ('tail', text.substring(start).trim());
    }
    // head / all 都从头取；all 由调用方给整章
    if (where == 'all') return ('all', text.trim());
    var end = win;
    final nl = text.lastIndexOf('\n\n', end);
    if (nl > 200) end = nl;
    return ('head', text.substring(0, end).trim());
  }

  String _titleFrom(String instruction) {
    final t = instruction
        .replaceAll(RegExp(r'[，。！？,.!?\n\r]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return t.length <= 12 ? (t.isEmpty ? '未命名' : t) : t.substring(0, 12);
  }

  /// 任务块。**故意写成条目**：实测条目能让它写满，纯口语会只写 1,700 字就收。
  /// 代价是它会思考 8 千字、多花几十秒 —— 用户接受，要的是步数。
  String _taskBlock(WriteIntent intent, int target, String cid, String scope) {
    final hi = (target * 1.15).round();
    if (intent.isEdit) {
      final range = switch (scope) {
        'head' => '这是这一章的开头部分',
        'tail' => '这是这一章的结尾部分',
        _ => '这是这一章的全部内容',
      };
      return '''
【这次要改什么】
$range，共约 $target 字。按用户的要求改，其余不动。

【硬要求】
1. **输出完整的这一章**：情节一段都不能跳过，但篇幅按上面的目标来。
   目标 $target 字，上下浮动别超过 15%；要压缩就精炼句子，不要删情节。
2. 只改用户点名的地方（措辞、节奏、气味、人物味道）；情节顺序、人物动作、
   物件、时间线一律保留原样。
3. 逐段改，保持原来的分段节奏。
4. 只输出正文，不要标题、不要"以下是修改后的版本"这类说明、不要在结尾写总结。''';
    }
    return '''
【这一章要写什么】
见下面的目标章节信息。

【硬要求】
1. 不少于 $target 字，不超过 $hi 字。写满之前不要收尾，不要写"未完待续"或任何总结。
2. 开头紧接【上一章结尾】，不要重新交代场景、不要复述前情。
3. 对话占三成以上，每个人说话有自己的口癖，不要所有人一个腔调。
4. 每个段落推进一件事：动作、信息或关系变化，任选其一。
   不要写"他感到""她意识到"这类概述。
5. 只输出正文，不要标题、不要分节、不要任何说明。''';
  }

  /// 去掉开头那些模型爱加的东西，以及拒答尾巴。
  String _clean(String raw) {
    var t = raw.trim();
    for (final p in ['以下是', '这是', '好的，', '好的。', '## ', '# ']) {
      if (t.startsWith(p)) {
        final nl = t.indexOf('\n');
        if (nl > 0 && nl < 80) t = t.substring(nl + 1).trim();
      }
    }
    const gate = "Sorry, I can't respond";
    final gi = t.indexOf(gate);
    if (gi >= 0) t = t.substring(0, gi).trim();
    return t;
  }

  /// 程序能判的错，就别让模型再读一遍去自查。
  String _checks(String text, int target) {
    final warn = <String>[];
    if (target > 0 && text.length < target * 0.6) {
      warn.add('只写了 ${text.length} 字（目标 $target）');
    }
    if (target > 0 && text.length > target * 1.3) {
      warn.add('超写 ${text.length - target} 字');
    }
    final paras = text.split(RegExp(r'\n\s*\n'));
    final seen = <String>{};
    for (final p in paras) {
      final k = p.trim();
      if (k.length < 30) continue;
      if (!seen.add(k)) {
        warn.add('有重复段落');
        break;
      }
    }
    if (!RegExp(r'[“"「]').hasMatch(text)) warn.add('整章没有对话');
    return warn.join('；');
  }
  /// 正文写作模型：`prefs.json` 的 `agents.drafter`。
  /// 空表示没单独配置，跟随调用方给的模型。
  /// 分段刻度（字）。`prefs.json` 的 `craft.segment_chars`：
  /// 0 关闭分段（回到一次写完），缺省 2000。
  /// 读失败一律按缺省走 —— 一个配错的字段不该让写不了字。
  int _craftSegmentChars() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return 2000;
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return 2000;
      final c = j['craft'];
      if (c is! Map) return 2000;
      final v = c['segment_chars'];
      if (v is num) return v.toInt();
      return 2000;
    } catch (_) {
      return 2000;
    }
  }

  String _drafterRef() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return '';
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return '';
      final agents = j['agents'];
      if (agents is Map) {
        final v = agents['drafter'];
        if (v is String && v.trim().isNotEmpty) return v.trim();
      }
      return '';
    } catch (_) {
      return '';
    }
  }

}
