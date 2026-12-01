/// Agent 主循环：模型自己决定查什么、写什么，直到给出结论。
///
/// 与 Python 版的关键差别不是逻辑，而是**取消与预算是从第一天就在的**：
/// 每一轮都要检查 [CancelToken]，步数/时间上限在循环条件里，不是事后补的保险丝。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'context.dart';
import 'brain.dart';
import 'builtin.dart';
import 'decision_ledger.dart';
import 'knowledge.dart';
import 'llm.dart';
import 'models.dart';
import 'paths.dart';
import 'plot_model.dart';
import 'prompt_store.dart';
import 'run_ledger.dart';
import 'scaffold.dart';
import 'runtime.dart';
import 'self_plan.dart';
import 'skills.dart';
import 'store_api.dart';
import 'stream_diag.dart';
import 'tools.dart';
import 'write_craft.dart';

/// 主提示的**内容**在 `prompts/zh/agent.json` 的 `sys.agent`。
/// 留这个 getter 只为了不打断已有的引用（e2e / 测试里看得到它）。
String get agentPrompt => PromptStore.instance.get('sys.agent');

// 12 步对思考型模型不够：它常先并行查 6-8 个工具，一轮就用掉大半预算，
// 还没走到产出就被砍断。Python 版给的是 60。
// 步数保险丝：防的是"工具反复失败还在空转"，不是防长任务。
// 整章重写 + 多轮委派轻松超过 40 步，所以放到 200。
const int maxSteps = 200;

/// 子代理 id。各自的 system 在 `prompts/zh/agent.json` 的 `sys.sub.<id>`。
/// 只有三个，是因为"再多"在单机场景下没有意义 —— 它们共用一个模型配额。
const List<String> subagentIds = ['researcher', 'editor', 'continuity'];

const int subMaxSteps = 6;
/// 挂钟限制。**0 = 不限时**。
///
/// 原来是 600 秒：写一整章两万字、或连跑十几次委派，很容易就撞线，
/// 撞上就是「本轮因【超过 600 秒】结束」—— 前面跑的全白费。
/// 长任务本来就该跑多久算多久，真正该管的是"没有进展"，那由步数和
/// 空闲超时（180s 无任何输出）负责。
const int maxRunSeconds = 0;

/// 会改动这本书的工具。只用来给决策台账打"干了什么"的标签，不影响权限。
const Set<String> writeTools = {
  'scaffold_book',
  'write_chapter',
  // 复数版本会一次写多章，之前漏在集合外 —— 决策台账里「改了哪几章」就记不全
  'write_chapters',
  'create_chapter',
  'update_character',
  'add_debt',
  'resolve_debt',
  'set_chapter_plan',
  'remember_preference',
  'forget_preference',
};

String _argsText(Map<String, Object?> args) {
  final parts = <String>[];
  for (final e in args.entries) {
    if (e.key == 'content') continue;
    var v = '${e.value}'.replaceAll('\n', ' ');
    if (v.length > 30) v = '${v.substring(0, 30)}…';
    parts.add('${e.key}=$v');
  }
  return parts.join(' · ');
}

String _actionLine(String name, Map<String, Object?> args) {
  final target =
      '${args['chapter_id'] ?? args['name'] ?? args['title'] ?? args['id'] ?? ''}'.trim();
  return target.isEmpty ? name : '$name $target';
}

/// 给界面的截断预览。子代理可能吐几千字，全塞进事件里没有意义 ——
/// 界面上那块区域本来就是折叠的，展开也只是看个大概。
String _previewOf(String text, int limit) {
  final t = text.trim();
  if (t.length <= limit) return t;
  return '${t.substring(0, limit)}…';
}

/// 写操作的产物（给界面生成可点的软链接）。
///
/// id 有两种来源：改已有对象时在 args 里；新建对象时是引擎生成的，
/// 只能从返回文本里取（`已新建资料 k016`）。
Map<String, Object?>? _artifactOf(
    String name, Map<String, Object?> args, String out) {
  String s(String k) => '${args[k] ?? ''}'.trim();
  switch (name) {
    case 'write_chapter':
      final cid = s('chapter_id');
      if (cid.isEmpty) return null;
      return {'kind': 'chapter', 'id': cid, 'label': '正文'};
    case 'create_chapter':
      final m = RegExp(r'(ch\d+)').firstMatch(out);
      if (m == null) return null;
      return {'kind': 'chapter', 'id': m.group(1), 'label': '新章'};
    case 'write_knowledge':
      final m = RegExp(r'已(?:新建|更新)资料 (k\d+)').firstMatch(out);
      if (m == null) return null;
      return {'kind': 'knowledge', 'id': m.group(1), 'label': '资料'};
    case 'write_global_knowledge':
      final m = RegExp(r'(k\d+)').firstMatch(out);
      if (m == null) return null;
      return {'kind': 'knowledge', 'id': m.group(1), 'label': '共享'};
    default:
      return null;
  }
}

/// 从工具参数里抽"这段结论关联了什么"。链式召回就是顺着这些 id 往下跳。
void _collectRefs(Map<String, Object?> args, Set<String> into) {
  for (final k in const ['chapter_id', 'chapter', 'name', 'character', 'id']) {
    final v = '${args[k] ?? ''}'.trim();
    if (v.length >= 2 && v.length <= 40) into.add(v);
  }
}

class AgentEvent {
  AgentEvent(this.type, this.payload);

  final String type;
  final Map<String, Object?> payload;

  Map<String, Object?> toJson() => {'type': type, ...payload};
}

class Agent {
  Agent({
    required this.store,
    required this.llm,
    Tools? tools,
    this.registry,
    this.maxToolChars = 4000,
  }) : tools = tools ?? Tools(store, llm: llm);

  final StoreApi store;
  final LlmClient llm;
  final Tools tools;

  /// 换通道时要用它挑候选。可以为空（探针/测试），那时退回「候选池第一个」。
  final Registry? registry;
  final int maxToolChars;

  /// 本进程里已经证明不可用的**通道**（模型 id 的第一段）。
  ///
  /// 实测踩过：gate 重试跨通道后选中了 `qoder/*`，网关那边缺
  /// `qoder-auth-wasm.wasm` 直接 ENOENT —— 再选一次还是它。记住，
  /// 同一个进程里不再往这些通道上撞。
  final Set<String> _deadChannels = {};

  /// 跑一轮。事件流与 Python 版同名：thinking / delta / tool_call / tool_result /
  /// final / error / stopped。
  Stream<AgentEvent> run({
    required String bookId,
    required String instruction,
    String modelRef = '',
    String chapterId = '',
    int tokenBudget = 0,
    CancelToken? cancel,
    int depth = 0,
    /// 界面尺寸（窗口宽高）。模型画 mermaid 时必须知道画布多宽，
    /// 否则它会排一条 12 个节点的横向流程 —— 挤成一团谁也看不清。
    Map<String, Object?>? viewport,
    /// 断点续跑：读上一轮没走完的日志，把已完成的工具结果接回 messages，
    /// 让模型从断的地方继续，而不是从头重做。
    bool resume = false,
    /// **预装材料**：写作类任务开工前就把「它要自己去查的东西」摆到桌上。
    ///
    /// 这是本轮唯一的提速手段 —— 不是换掉 agent，而是不让它为已知的东西往返。
    /// 实测不预装时一次润色跑 26 步（read_knowledge 9 次 / update_plan 5 次）。
    ContextPack? preload,
    /// 只给这几件工具（null = 全部）。
    /// 收窄工具面同样是为了少走弯路，不是限制它该做的判断。
    Set<String>? toolNames,
  }) async* {
    final book = store.get(bookId);
    if (book == null) {
      yield AgentEvent('error', {'message': '项目不存在：$bookId'});
      return;
    }

    // 对话不预读正文：agent 需要时自己 read_chapter（省一轮上下文，也省一次磁盘读）
    // 知识库检索：命中就带上，没命中就不占上下文
    final kb = KnowledgeBase(store);
    // **写作时的默认边界：不混全局库**。
    // 全局库是所有书共享的，检索会以 0.88 的权重把别书的人物/设定带进来
    // （命中虽然标了「全局｜来自《X》」，但模型在长上下文里根本分不清，
    // 写第 90 章时会突然写出另一本书的人名）。
    // 想要共享就显式打开：prefs.knowledge.globalInAgent = true。
    final hits = kb.search(
      bookId,
      instruction,
      limit: 4,
      withGlobal: _globalKnowledgeInAgent(),
    );
    // 索引常驻：模型先知道"库里有哪几篇、各讲什么"，再决定要不要读全文
    final indexText = kb.indexBlock(bookId);
    // 用户立过的写作规矩，按 scope 过滤后进 system —— 写之前就知道，不是写完再挑错。
    // 之所以从 tools.prefs 拿而不是新建一个：同一个进程里两边必须是同一份账本。
    final volume = chapterId.isEmpty ? 0 : (book.chapter(chapterId)?.volume ?? 0);
    final hardRules =
        tools.prefs.hardRulesFor(bookId, chapterId: chapterId, volume: volume);
    // 之前做过的结论：按「同一章」和「指令里提到的词」召回，不是按时间硬塞。
    // 这是链式召回的第一跳 —— 返回条目本身带 refs，模型可以顺着再问一次。
    final prior = DecisionLog(store.root)
        .matching(bookId, chapterId: chapterId, text: instruction, limit: 3);
    // 外置大脑：只把 L0 摘要塞进上下文（预算 600 字），L1/L2 由模型按需现取。
    // 检索轨迹写进 brain/traces.jsonl，答错了能回看它当时先看的是哪个目录。
    final brainHits = BrainStore(store).find(bookId, instruction, limit: 5);
    // 对话用 `agent` 任务：不叠「只输出正文」的任务描述，也不背原文块与文风锚点。
    // 文风是「写的时候」才需要的，对话里它只是噪音，还要白扫 12 章去算。
    // **常驻文档必须真的进上下文**。
    //
    // 以前 `alwaysDocs()` 只在 `/v1/llm/stream`（单轮写作）和 knowledge-block
    // 接口里被调用，agent 这条路一次都没有 —— 界面上的「常驻」开关对 agent
    // 完全无效（2026-11-18 用户反馈）。
    //
    // 但也不能全文灌：实测一篇规范 32430 字，全量进来每轮多两万多 token。
    // 这里给「标题 + 开头 900 字」，并告诉它全文怎么取 —— 规范的通则一般都在
    // 开头，细则等真要用时再 read_knowledge。
    // **全文**，不截断：勾常驻就是每轮都要在场。
    // 单独成块（alwaysText），不占 knowledge 那 2400 字的预算。
    final alwaysBlock = () {
      final kb = KnowledgeBase(store);
      final docs = kb.alwaysDocs(book.id);
      if (docs.isEmpty) return '';
      final parts = <String>[];
      for (final d in docs) {
        parts.add('## ${d.title}（id=${d.id}）\n${kb.readText(book.id, d.id)}');
      }
      return parts.join('\n\n');
    }();

    final pack = assemble(book, task: 'agent', instruction: instruction,
        chapterId: chapterId,
        // 索引告诉它"库里有哪几篇"，命中片段给"这次可能用得上哪几段"。
        // 全文一律靠 read_knowledge / grep_knowledge 现取 —— 不再全量灌。
        alwaysText: alwaysBlock,
        knowledge: [
          if (indexText.isNotEmpty) indexText,
          for (final h in hits) '〔${h.label}〕${h.snippet}',
        ],
        brain: [
          for (final h in brainHits) '${h.node.uri}｜${h.node.l0}',
        ],
        // 老构建产物里还没有 brain.json —— 缺提示词不该让整轮对话起不来。
        brainGuide: () {
          try {
            return PromptStore.instance.get('sys.brain');
          } on PromptMissing {
            return '';
          }
        }(),
        // 给常驻留位置：默认 1200 字会被一篇规范的开头就吃光
        budget: {...defaultBudget, 'knowledge': 2400},
        skills: SkillStore(store).systemAddon(book.id),
        uiHint: _uiHint(viewport),
        hardRules: hardRules,
        history: [for (final d in prior) d.line]);
    // 「这次要动哪几章」—— 只从指令里认，认不出就是空。工作单和台账投影
    // 后半段都靠它，否则「还剩 N 章没动」这句话永远说不出来。
    final taskChapters = chaptersInInstruction(book.chapters, instruction);
    // 多步任务：按**指令字面**判，不听模型自评 —— 实测它会 12 秒 2 次工具
    // 就把「各读一遍然后对比」当成一件事做完了。见 self_plan.planWorthy。
    final multiStep = depth == 0 && planWorthy(instruction);
    final staged = depth == 0
        ? [
            // 工作单（按章派活）与多步提示互补：前者管「点了多章」，
            // 后者管「只点一章」和「没点章号但动作是复合的」。
            stageHint(taskChapters),
            if (multiStep && taskChapters.length < 2) multiStepHint(),
          ].where((s) => s.isNotEmpty).join('\n\n')
        : '';
    final pre = preload;
    final messages = <Map<String, Object?>>[
      {
        'role': 'system',
        'content': [
          agentPrompt,
          pack.system,
          // 工具面被收窄时，先把它说清楚。
          //
          // 不收窄的时候模型看到的就是全部工具，没什么可说；收窄之后它容易
          // 把「本轮没挂这个工具」理解成「这个环境坏了」，然后转头去跟用户
          // 解释为什么自己做不了（2026-11-19 实拍）。这里直接摊开：
          // 挂了哪几件、缺了就用手上的做，别臆造也别汇报环境故障。
          if (toolNames != null)
            '【本轮工具面】${toolNames.toList()..sort()}。\n'
                '只挂了这些，是为了让你少绕路，不是环境故障。\n'
                '能用现有的做就直接做；确实缺某件工具才能做的事，说清缺哪个、'
                '为什么非它不可 —— **不要**跟用户说「很多工具不可用」。',
          if (pre != null)
            '【材料已经备好】\n'
                '下面这些就是这一轮要用的材料。**直接动手，不要再去 read_chapter / '
                'read_knowledge 逐个查**；确实缺某一段再去取，取一次就够。\n'
                '判断和取舍仍然由你做 —— 但别再为了「确认一下」而多跑几轮。\n\n'
                '【写作粒度：一章一次写完，多章并行】\n'
                '写或改写**一整章**时，**只调用一次 write_chapter**：brief 里说清整章'
                '要写成什么样（保什么、改什么、多少字），让写作模型一次产出整章。\n'
                '要**连写多章**（2–5 章）时，用 `write_chapters` 一次给多个 '
                '{chapter_id, brief}：各章由写作器**并发**产出（一次 3 章），'
                '不要一章一章排队调 write_chapter —— 那样每个往返都要重带全部历史。\n'
                '不要按场景/段落拆成多次调用 —— 实测那样会把一章切成二十几次往返。\n'
                '只有两种情况才再调一次：① 回执说「输出被截断」，那就接着写尾部；'
                '② 已经写完但某句要改，用 mode=patch。\n\n'
                '${pre.system}',
        ].join('\n\n'),
      },
      // 最近几轮对话：只回灌「他说的」和「我结论的」，不回放工具协议结构 ——
      // 半截 tool_calls 会让模型读到残废的 JSON（Python 版踩过）。
      ..._historyMessages(bookId, rounds: 3),
      {
        'role': 'user',
        // **工作单**：指令里点了章号的，就在正文最前面把「这次是几章、按什么
        // 顺序、每章只做两件事」写死。这是编排的前一半：没有它，模型只知道
        // 「用户要改点东西」，不知道这一轮的**终点**在哪，于是边走边看。
        'content': [
          if (staged.isNotEmpty) staged,
          pack.userText,
          if (pre != null) pre.userText,
        ].join('\n\n'),
      },
    ];
    // **上下文构成**：把「这一轮到底喂了什么」拆给界面看。
    //
    // Agent 通道以前从来不发这个事件 —— 面板只能写死一句「由 Agent 自带」，
    // 那一块永远是个空壳。这里不减一刀：pack 是开工时装配的那一份，
    // 后续轮次只会追加工具结果，构成本身不会再变。
    final ctxParts = <Map<String, Object?>>[
      if (pack.system.isNotEmpty)
        {'name': '系统提示 + 指令模板', 'chars': pack.system.length},
      for (final b in pack.blocks) {'name': b.label, 'chars': b.text.length},
    ];
    if (ctxParts.isNotEmpty) {
      yield AgentEvent('context', {
        'chars': pack.system.length + pack.chars,
        'used': pack.tokens,
        'parts': ctxParts,
      });
    }
    // ---- 任务档案：每次运行单独一个文件，**永不清理** ----
    //
    // 这里只做"记录"，不做"自动续跑"。是否接着某次任务，由用户发话、
    // 由模型自己用 list_agent_runs / read_agent_run 去找 —— 不问自续
    // 会把它没让你做的事也做了。
    final runs = depth == 0 ? AgentRuns(store, bookId) : null;
    final runId = runs?.start(instruction) ?? '';

    // 「正文写作模型」：设置页写进 prefs.json 的 `agent.drafter`。
    // 非空时 write_chapter 的字句由它产出，主模型只负责给 brief。
    // （以前这配置存下来了，但全引擎没有一处读它 —— 界面上是个摆设。）
    final drafterRef = _drafterRef();

    final started = DateTime.now();
    var steps = 0;
    var totalIn = 0;
    var totalOut = 0;
    // 缓存命中也要累计：原来 final 里发的是「最后一轮」的 cached，
    // 整场跑下来缓存命中被严重低估。
    var totalCached = 0;
    final wroteSteps = <Map<String, Object?>>[];
    final wroteActions = <String>[];
    final wroteRefs = <String>{};
    var persisted = false;
    // 任务台账：给这次运行一个「单元」概念（见 run_ledger.dart 的长注释）。
    // 没有它，一条「改 3 章」的指令会变成 67 轮漫游 —— 因为模型看不到
    // 「我在 ch043 上已经花了 24 轮」这种事实。
    final ledger = RunLedger()..planRequired = multiStep;
    var toolCallsDone = 0;
    var searchCalls = 0;
    // 多步任务被「先写计划」挡回去的次数。只挡两次，防死锁。
    var planBlocked = 0;
    // 「平台门」是否已经自动换过模型。只换一次：换完还是被拦，说明整批号都带门。
    var gateRetried = false;

    /// 一轮结束时落两本账：给用户看的会话（turns）+ 给模型看的结论（decisions）。
    /// 任一本写失败都不能影响已经流给前端的内容，所以各自 try/catch。
    void finish({String answer = '', String error = '', String stop = ''}) {
      if (persisted) return;
      persisted = true;
      final elapsedMs = DateTime.now().difference(started).inMilliseconds;
      persistTurn(
        bookId: bookId,
        chapterId: chapterId,
        instruction: instruction,
        answer: answer,
        error: error,
        stop: stop,
        model: modelRef,
        steps: wroteSteps,
        stepCount: steps,
        elapsed: elapsedMs,
        inTokens: totalIn,
        outTokens: totalOut,
        cachedTokens: totalCached,
        actions: wroteActions,
        refs: wroteRefs.toList(),
      );
      // **收尾行必须无条件写**，包括出错和主动停止。
      //
      // 以前只有「模型自己给出结论」那一条路会写 done，出错/超预算直接 return，
      // 于是那个 jsonl 永远没有 done —— `AgentRuns.unfinished()` 会把每次失败
      // 都当成「做了一半断掉的」，模型下次读档时也分不清「失败」与「没跑完」。
      //
      // 同时把「为什么结束」与消耗一并落下：只看 result 的日志，
      // 事后无法回答「这一轮是被截断了吗」。
      try {
        runs?.add(runId, {
          't': 'done',
          'stop': stop,
          if (error.isNotEmpty) 'error': error,
          'chars': answer.length,
          'steps': steps,
          'tool_calls': toolCallsDone,
          'elapsed_ms': elapsedMs,
          'usage': {'in': totalIn, 'out': totalOut, 'cached': totalCached},
          'result': answer,
        });
      } catch (_) {
        // 收尾记账失败不该影响交付
      }
      // 台账落盘：下次再看这次运行，能直接读到「ch043 整章覆盖 6 次」这种事实，
      // 不必再从 96 条工具调用里反推。这是衡量编排是否收敛的唯一硬指标。
      // 只有计划没有落笔的运行也要写 —— 「它计划了但没做」正是最该留档的形态。
      if (ledger.touched.isNotEmpty || ledger.plan != null) {
        try {
          runs?.add(runId, {
            't': 'ledger',
            'step': steps,
            'tool_calls': toolCallsDone,
            'chapters': ledger.toJson(),
          });
        } catch (_) {
          // 记账失败不该影响交付
        }
      }
    }

    // **本轮工具面只算一次。**
    //
    // 以前主路径按 `toolNames` 过滤，而换通道重试那条直接把 `tools.schemaList`
    // 全量塞进去 —— 同一次对话里工具面会**中途从 24 个跳到 42 个**：
    // token 突然涨八百，模型还会重新看到一堆它刚才没有的工具，开始乱调。
    final toolSchemas = <Map<String, Object?>>[
      for (final t in tools.schemaList)
        if (toolNames == null ||
            toolNames.contains('${(t['function'] as Map?)?['name'] ?? ''}'))
          t,
      // 三个内置工具不在 `specs` 里，要按名字单独判 ——
      // 以前只有 `toolNames == null` 才给 delegate/digest，于是**只要传了工具面
      // 就静默失去「并行参谋」和「批量摘要」**：不报错，只是忽然变慢变笨。
      if (toolNames == null || toolNames.contains('update_plan')) _planSpec,
      if (toolNames == null || toolNames.contains('delegate')) _delegateSpec,
      if (toolNames == null || toolNames.contains('digest_chapters')) _digestSpec,
    ];

    while (true) {
      cancel?.throwIfCancelled();
      steps++;
      if (steps > maxSteps) {
        final why = '超过 $maxSteps 步';
        finish(stop: why);
        yield AgentEvent('stopped', {'reason': why});
        return;
      }
      if (maxRunSeconds > 0 &&
          DateTime.now().difference(started).inSeconds > maxRunSeconds) {
        final why = '超过 $maxRunSeconds 秒';
        finish(stop: why);
        yield AgentEvent('stopped', {'reason': why});
        return;
      }
      if (tokenBudget > 0 && totalIn + totalOut > tokenBudget) {
        final why = '超过 token 预算 $tokenBudget';
        finish(stop: why);
        yield AgentEvent('stopped', {'reason': why});
        return;
      }
      // **计划做完还在动** —— 这是比「读了几次」更准的空转判据：
      // 它自己写下的步骤已经全部完成，剩下的动作只能是在找安全感。
      // 放在 readStreak 之前判：后者是兜底网，前者才是「该收尾了」。
      if (ledger.planDoneButWorking) {
        final why = '计划 ${ledger.plan!.total} 步已全部完成，之后又调了 '
            '${ledger.toolCalls - ledger.plan!.settledAtCall} 次工具 —— '
            '该给结论了，不是还有事没做';
        finish(stop: why);
        yield AgentEvent('stopped', {'reason': why});
        return;
      }
      // **不再按「读了几次」硬停**。
      //
      // 原来这里是 `readStreak >= 8 && 同章 >= 3` 就结束这一轮。实测误伤率太高：
      // 「读 3 章、每章读 3 遍」是正常核对，也会触顶（用户截图就是 ch010 读 3 次、
      // 连读 8 次被掐）。而计数根本证明不了「该不该收」—— 该不该收由模型自己
      // 写下的计划来判断（见上一条 planDoneButWorking）。
      //
      // 现在只保留提示（readNudge，在同章重复读时给一句"已经读过这段"），
      // 真正的兜底是步数上限（maxSteps）与 token 预算 —— 那两个是资源约束，
      // 不会替模型做判断，只是不让它无限烧钱。
      //
      // **但 2026-11-20 实测证明还差一道闸**：同章热读 12 次仍不收手
      // （那次写五章 read_chapter 81 次），因为「读」本身不写计划、
      // planDoneButWorking 永远不成立。这里的硬停**只掐最极端的重复读**：
      // 同一章在一段连续读里被读 12 次以上 —— 通读全书永远碰不到
      // （30 章各读一遍 = 每章 1 次），只有原地打转才会触发。
      if (ledger.streakHotReads >= 12) {
        final why = '同一章 ${ledger.streakHotChapter} 在本次运行里被读了 '
            '${ledger.streakHotReads} 次，中间没有写 —— 已经不是在找材料，'
            '强制收束（要改就直接 write_chapter 的 patch，别再读）';
        finish(stop: why);
        yield AgentEvent('stopped', {'reason': why});
        return;
      }

      yield AgentEvent('thinking', {'step': steps});

      // 一轮 = 一次流式调用；正文边收边发，工具调用在收尾时拿到
      LlmReply? reply;
      LlmError? failure;
      // 拒答签名的短缓冲：见下面 delta 处理。
      var hold = '';
      // 这一轮已经撞上门签名：后面的增量一律不发（门替换后会继续吐字）。
      var gateHit = false;
      final roundWatch = Stopwatch()..start();
      // **空闲超时**：上游挂着不发数据时，await for 会永远等下去 ——
      // 这一轮不返回，界面就一直「正在执行」，看起来就是卡死。
      // 180 秒是「两个帧之间」的间隔，思考型模型首字最多也就几十秒。
      try {
      await for (final delta in llm.stream(
        modelRef: modelRef,
        messages: messages,
        tools: depth == 0 ? toolSchemas : null,
        caps: depth == 0 ? ['chat', 'tools'] : ['chat'],
        purpose: 'agent',
        bookId: bookId,
        cancel: cancel,
      ).timeout(
        const Duration(seconds: 180),
        onTimeout: (sink) => sink.addError(
          LlmError('模型 ${modelRef.isEmpty ? '(默认)' : modelRef} '
              '超过 180 秒没有任何输出，已中断', code: 'stalled'),
        ),
      )) {
        // **拒答句不外流**。
        //
        // 门会在流中途把正文换成那句固定英文；等 `final` 再剥已经晚了 ——
        // 用户先看到一段正常内容，紧接着**单独冒出**一句
        // 「Sorry, I can't respond to this question.」，看起来像两个人说话。
        // 这里用一个小缓冲把它挡在界面之外：一旦出现拒答签名就停止转发，
        // 这一轮结束由 `_answerProblem` 判 gate 并换通道重试。
        if (delta.text.isNotEmpty && !gateHit) {
          hold += delta.text;
          final gi = hold.indexOf(_gateSig);
          if (gi >= 0) {
            // 签名**之前**那段是真正文，照发；之后的整段作废。
            // 直接丢弃整个 hold 会把最后二三十字正常内容也吃掉。
            if (gi > 0) {
              yield AgentEvent('delta', {'content': hold.substring(0, gi)});
            }
            hold = '';
            gateHit = true;
          } else {
            // **尾巴留 32 字不发**。门会把那句英文拆成
            // 「\n\nSorry」/「, I can't respond」/「 to this question.」三段，
            // 逐段检查拼不出完整签名，前半句就会漏到界面上。
            const keep = 32;
            if (hold.length > keep) {
              yield AgentEvent('delta', {
                'content': hold.substring(0, hold.length - keep)
              });
              hold = hold.substring(hold.length - keep);
            }
          }
        }
        // 思考型模型前几十秒只吐 reasoning_content。不转发的话，界面上
        // 那几十秒是彻底空白的，然后工具调用突然一起涌出来 ——
        // 用户看到的就是「步骤没加载、40 秒后突然爆一串」。
        if (delta.reasoning.isNotEmpty) {
          yield AgentEvent('reasoning', {'content': delta.reasoning});
        }
        if (delta.reply != null) reply = delta.reply;
        if (delta.error != null) failure = delta.error;
      }
      } on LlmError catch (e) {
        // 空闲超时走这条：转成可读的 error 事件，而不是抛成 500
        failure = e;
      } catch (e, st) {
        // **模型通道的非 LlmError 异常必须在这里接住**（2026-11-22）。
        //
        // 实测：网关（8399）没起时 `SocketException: 远程计算机拒绝网络连接`
        // 直接穿透这一层 —— 因为它不是 LlmError，而这里原来只有
        // `on LlmError`，没有通用 catch。后果是 **整轮静默消失**：
        // 前端收不到 final/error/stopped，只看到"运行莫名停止"，
        // 台账里也只有一个「引擎异常结束」。
        //
        // 转成 LlmError(code: 'channel') 后，会走正常的失败处理：
        // 换通道重试 → 都不行就发一条说清原因的 error 事件。
        failure = LlmError('$e', code: 'channel');
        stderr.writeln('[agent] 通道异常（非 LlmError）：$e\n'
            '${st.toString().split('\n').take(6).join('\n')}');
      }
      // 缓冲里还剩东西：补发，否则最后二三十字会凭空消失。
      if (hold.isNotEmpty && !gateHit) {
        yield AgentEvent('delta', {'content': hold});
      }

      // **平台门自动重试一次**。
      //
      // 上游风控会把正文整段换成固定英文话术（finish 伪装成 stop、usage 不回来）。
      // 实测同一账号换个模型往往就过，而候选链里本来就有备选 —— 让用户手动
      // 去设置页换模型，是把这个成本转嫁给最贵的一环。
      //
      // 只重试一次，且只在「没有工具调用」时：一旦它已经开始动手，
      // 换模型重来会让同一批工具调用重复执行。
      // **不要求 toolCalls 为空**。实测门只替换正文，工具调用照常发出：
      // 第一轮落成「42 字拒答 + read_chapter 调用」，旧条件因此直接跳过，
      // 主代理带着一句拒答继续跑。这里在**执行工具之前**重试，没有副作用。
      //
      // 触发条件不止 `gate`：buddy 上的 DeepSeek 更常见的是**自己写一段
      // 中文拒答**（200–400 字、有 usage、finish=stop，结尾往往不是标准拒绝句），
      // 于是被判成 `soft_cut`，以前永远走不到重试。而同一句话在 trae 上就是
      // 能直接写的 —— 这种「换个通道就过」的情况必须自动换。
      final why0 = failure == null && reply != null ? _answerProblem(reply) : null;
      final refuse0 = reply != null && _bodyRefusal(reply.content);
      final wantRetry = _autoSwitchChannel() &&
          (why0 == 'gate' || why0 == 'refusal' || refuse0);
      if (failure == null && reply != null && !gateRetried && wantRetry) {
        gateRetried = true;
        // gate（协议层拦截）值得多换几个通道 —— 有的通道在本机根本不可用；
        // 模型自拒只换一次，换两次以上多半是把整池都试一遍，纯烧钱。
        final maxAttempts = why0 == 'gate' ? 3 : 1;
        var from = reply.model;
        // **最多换 3 个通道**。候选池里有的通道在本机根本不可用
        // （实测跨通道选中 qoder，网关缺 `qoder-auth-wasm.wasm` 直接 ENOENT），
        // 一次换不过就换到能用的那个 —— 但也不能无限换，换三次都不行说明
        // 整批号都被同一条策略管着。
        for (var attempt = 0; attempt < maxAttempts; attempt++) {
          final alt = _gateFallback(from);
          if (alt.isEmpty) break;
          runs?.add(runId, {
            't': 'gate_retry',
            'step': steps,
            'from': from,
            'to': alt,
            'attempt': attempt + 1,
          });
          yield AgentEvent('gate_retry', {
            'from': from,
            'to': alt,
            // 面板那行只有一行的宽度，写长了一句就被截成「（不是模型拒绝），已换…」
            // 那种半截话。只留**做了什么**：换了哪个模型。
            'message': '通道拦截 · 已换 ${alt.split('/').last} 重试',
          });
          reply = null;
          failure = null;
          var rhold = '';
          var rgate = false;
          try {
            await for (final delta in llm.stream(
              modelRef: alt,
              messages: messages,
              tools: depth == 0 ? toolSchemas : null,
              caps: depth == 0 ? ['chat', 'tools'] : ['chat'],
              purpose: 'agent',
              bookId: bookId,
              cancel: cancel,
              skipModel: from,
            ).timeout(
              const Duration(seconds: 180),
              onTimeout: (sink) => sink.addError(
                LlmError('换模型重试也超过 180 秒没有任何输出', code: 'stalled'),
              ),
            )) {
              if (delta.text.isNotEmpty && !rgate) {
                rhold += delta.text;
                final gi = rhold.indexOf(_gateSig);
                if (gi >= 0) {
                  if (gi > 0) {
                    yield AgentEvent('delta', {'content': rhold.substring(0, gi)});
                  }
                  rhold = '';
                  rgate = true;
                } else {
                  const keep = 32;
                  if (rhold.length > keep) {
                    yield AgentEvent('delta', {
                      'content': rhold.substring(0, rhold.length - keep)
                    });
                    rhold = rhold.substring(rhold.length - keep);
                  }
                }
              }
              if (delta.reasoning.isNotEmpty) {
                yield AgentEvent('reasoning', {'content': delta.reasoning});
              }
              if (delta.reply != null) reply = delta.reply;
              if (delta.error != null) failure = delta.error;
            }
          } on LlmError catch (e) {
            stderr.writeln('[agent] LlmError: ${e.message}');
            failure = e;
          } catch (e, st) {
            stderr.writeln('[agent] 非 LlmError: $e\n'
                '${st.toString().split('\n').take(5).join('\n')}');
            // 网关自己的 500 会冒成普通异常，不是 LlmError —— 比如 qoder
            // 缺 `qoder-auth-wasm.wasm` 时返回的那条 ENOENT。
            // 不接住的话整轮直接失败：用户看到「换通道 → 报错」，
            // 而不是「这个通道不行，换下一个」。
            failure = LlmError('$e', code: 'channel');
          }
          if (rhold.isNotEmpty && !rgate) {
            yield AgentEvent('delta', {'content': rhold});
          }
          final got = failure == null && reply != null;
          final why = got ? (_answerProblem(reply) ?? '') : 'error';
          final stillRefuse = why.isNotEmpty || (reply != null && _bodyRefusal(reply.content));
          if (!stillRefuse) break;   // 这次真拿到东西了
          // 这个通道也不行（报错 / 空 / 又被拦）：记下来，别在同一个进程里再撞。
          final parts = alt.split('/');
          if (parts.length >= 2) _deadChannels.add(parts[1]);
          from = reply?.model ?? from;
        }
      }

      // 每轮一条**流诊断**。这是以前完全没有的信息：日志里只有 asst 的正文
      // 和 calls，看不出这一轮是「说完了」还是「被关了」。
      if (reply != null) {
        final d = reply.diag;
        runs?.add(runId, {
          't': 'stream',
          'step': steps,
          'ms': roundWatch.elapsedMilliseconds,
          'model': reply.model,
          'usage': reply.usage.toJson(),
          'brief': d?.brief ?? '(无诊断)',
          if (d != null) ...d.toJson(),
        });
      }

      if (failure != null) {
        // **报错要说清"这是谁的错"**。
        //
        // 实测（2026-11-20）：`agents.agent` 被配成 `jethub/qodercn/dfmodel`，
        // 而 JestHub 宿主目录缺 `qoder-auth-wasm.wasm` —— 界面上只有一行
        // `ENOENT: no such file or directory, open '<HARNESS_ROOT>//1//jethub//...'`。
        // 用户完全看不出这是"模型通道坏了"还是"书稿坏了"，只能来问一句"这个怎么回事"。
        final text = _explainFailure(failure, modelRef);
        finish(error: text);
        yield AgentEvent('error', {'message': text, 'code': failure.code});
        return;
      }
      if (reply == null) {
        finish(error: '模型没有返回内容（流中断）');
        yield AgentEvent('error', {'message': '模型没有返回内容（流中断）'});
        return;
      }
      totalIn += reply.usage.input;
      totalOut += reply.usage.output;
      totalCached += reply.usage.cached;

      if (reply.toolCalls.isEmpty) {
        // 收尾这一轮也要验完整性 —— 以前这里无条件信任 `reply.content`。
        //
        // 实测（runs/20261115-130228.jsonl）：65 步、70,816 输出 token 之后，
        // 总结只回了 461 字，尾巴是「**几个有」+ 一句英文拒答；
        // turns.jsonl 里 `error='' stop=''`，整轮记为成功，用户看到的
        // 就是面板上那段「莫名截断」。判据本来就在 `reply.diag` 里，
        // 只是从来没人读。
        final why = _answerProblem(reply);
        if (why != null) {
          runs?.add(runId, {
            't': 'cut',
            'step': steps,
            'where': 'final',
            'reason': why,
            'diag': reply.diag?.brief ?? '',
            'chars': reply.content.length,
            'tail': tailOf(reply.content),
          });
          yield AgentEvent('warning', {
            'kind': why,
            'message': _cutHint(why, reply.content.length),
            'tail': tailOf(reply.content),
          });
        }
        // **模型没给出结论时，用台账补一句**。
        //
        // 实测 run 20261115-175748（项目 3）：21 步、改了 6 章，
        // 最后一步被通道拦截（in 0 / out 0、正文空），面板上就只剩
        // 「输出不完整 · empty · 0 字」。**活是干完了的** —— 6 章的 patch
        // 早就落盘了，只是没人把它说出来。任务产出不该和"模型最后说了什么"
        // 绑死：模型被掐，不代表这一轮白干。
        var content = reply.content;
        // **拒答句不能进历史**。流式那一层只挡了界面上的 delta，
        // 但 `finish(answer: ...)` 还会把它写进 turns.jsonl，
        // 界面刷新后照样渲染成一个独立气泡（用户 18:27 那张截图就是这么来的）。
        if (_hasRefusalTail(content) || content.contains(_gateSig)) {
          content = _stripRefusalTail(content).trim();
        }
        if (content.trim().isEmpty) {
          content = ledger.touched.isNotEmpty
              ? _ledgerSummary(bookId, ledger)
              : '这一轮没有产出内容（通道拦截或模型没回话）。';
        }
        // 先落盘再吐 final：前端收到 final 会立刻拉一次会话，
        // 晚一步写就会出现「刚答完却拉不到这一轮」的空窗。
        finish(answer: content, stop: why == null ? '' : '输出不完整：$why');
        yield AgentEvent('final', {
          'content': content,
          'usage': {
            'input_tokens': totalIn,
            'output_tokens': totalOut,
            'cached_tokens': totalCached,
          },
          'steps': steps,
          'model': reply.model,
          if (why != null) 'cut': why,
          if (reply.diag != null) 'finish': reply.diag!.finish,
        });
        return;
      }

      // 工具调用轮：先把累计用量推一次再继续。
      //
      // 账本要等回合结束（finish → persistTurn）才落，所以界面底部那三格
      // 以前整个任务期间都不动，跑完才一次性跳上去。每一步都推一次，
      // 前端用「账本 + 这一点实时值」渲染，过程里就看得见消耗在涨。
      // **必须包在 usage 键里**：前端按 `ev['usage']` 解析（与 final 同一套）。
      // 早先是平铺在 payload 顶层的，客户端读不到 → 整个长任务期间三格都是 0。
      yield AgentEvent('usage', {
        'usage': {
          'input_tokens': totalIn,
          'output_tokens': totalOut,
          'cached_tokens': totalCached,
        },
        'steps': steps,
      });

      // 回填 assistant 的 tool_calls（协议要求，否则下一轮 400）
      //
      // 这一行同时是**这一轮的档案**：以前只有 text + calls，事后想回答
      // 「这轮花了多少 token、上游说完了没有」只能去 usage.jsonl 里靠时间戳对。
      runs?.add(runId, {
        't': 'asst',
        'step': steps,
        'text': reply.content,
        'calls': [for (final c in reply.toolCalls) c.toJson()],
        'model': reply.model,
        'finish': reply.finish,
        'chars': reply.content.length,
        'ms': roundWatch.elapsedMilliseconds,
        'usage': reply.usage.toJson(),
      });
      messages.add({
        'role': 'assistant',
        'content': reply.content,
        'tool_calls': [for (final c in reply.toolCalls) c.toJson()],
      });

      for (final call in reply.toolCalls) {
        cancel?.throwIfCancelled();
        final args = Tools.parseArgs(call.arguments);
        yield AgentEvent('tool_call', {'name': call.name, 'args': args});
        toolCallsDone++;
        ledger.toolCalls++;
        final toolWatch = Stopwatch()..start();
        String out;
        // 任务台账：翻页前 / 落笔前的**判定**（只判定，不记账）。
        // 写在分支链之前，是为了在调用写作模型之前就拦住 —— 否则先花一次
        // 委派、再发现不该写，钱已经付了。
        // 记账放在分支之后（见 `ledger.recordWrite`），按「回执是否真的写进去」
        // 算额度，这样被护栏挡回去的尝试不占次数。
        String? ledgerBlock;
        // 单轮 search_text 上限：曾经一次润色调了 18 次去"核对原句"，18 个往返。
        // 摘掉它会让任务缺能力（用户问"书里提过玉佩吗"就没法答），
        // 所以留着但封顶 —— 超过就明确告诉它用回执里的摘录继续。
        if (call.name == 'search_text' && ++searchCalls > 4) {
          ledgerBlock = '本轮 search_text 已用 4 次，够了。\n'
              '要改哪句，用 read_chapter 的摘录或 write_chapter 的 patch（old 逐字抄）；'
              '再搜不会得到新信息，只会多花往返。';
        } else if (call.name == 'read_chapter') {
          ledgerBlock = ledger.allowRead('${args['chapter_id'] ?? ''}',
              int.tryParse('${args['offset'] ?? 0}') ?? 0);
        } else if (call.name == 'write_chapter') {
          ledgerBlock = ledger.allowWrite(
              '${args['chapter_id'] ?? ''}', '${args['mode'] ?? ''}');
        }

        // 「先骨架，后正文」的硬门。
        //
        // 必须在分支链最前面：配了写作模型时，write_chapter 走的是下面那条
        // drafter 分支，根本不经过 tools.execute —— 门放在工具实现里会漏。
        String? skeletonBlock;
        if ((call.name == 'write_chapter' || call.name == 'write_chapters') &&
            !hasSkeleton(store, bookId)) {
          skeletonBlock = '拒绝写正文：这本书还没有章节、也没有骨架。\n'
              '→ 先用 scaffold_book 建大纲 / 角色卡 / 章节蓝图，把摘要给用户确认；\n'
              '→ 用户嫌流程长、要直接写，也用 scaffold_book（只给 chapters + 极简 logline）'
              '先把章节结构落下来，再回来写。';
        }

        if (skeletonBlock != null) {
          out = skeletonBlock;
        } else if (ledgerBlock != null) {
          out = ledgerBlock;
        } else if (ledger.planRequired &&
            (ledger.plan == null || ledger.plan!.isEmpty) &&
            call.name != 'update_plan' &&
            planBlocked < 2) {
          // **硬门**：多步任务还没写计划，前两次动手直接挡回。
          //
          // 软提示实测不管用：真网关跑「各读一遍再对比」，它照样先读两章、
          // 读完才补一个计划，而且状态乱填。既然它自己排不出顺序，
          // 就先不让它动手 —— 计划补上之后，执行与收束仍然靠它自己。
          // 只挡两次：真有简单任务被误判成多步，也不会卡死。
          planBlocked++;
          out = '先别动手。这次是多步任务（指令里有「各 / 分别 / 然后」这类词），'
              '你还没有计划。\n'
              '现在调 update_plan 写下 2–4 步，最后一步写「给结论」，'
              '再回来做这一步。\n'
              '（只写当前正在做的那一步为 doing，其余 todo。）';
          runs?.add(runId, {
            't': 'plan_block',
            'step': steps,
            'tool': call.name,
            'n': planBlocked,
          });
        } else if (call.name == 'update_plan') {
          // **自我收束的入口**。模型自己写「做几件事、做到第几步」，
          // 之后每轮的台账投影都会把它摆回上下文 —— 它才有「还剩几步」这个
          // 可以停的判据。整份替换，不做增量合并：每次重写就是重新审视一遍。
          final raw = args['steps'];
          final planSteps = <PlanStep>[];
          if (raw is List) {
            for (final e in raw) {
              final s = PlanStep.fromJson(e);
              if (s != null) planSteps.add(s);
            }
          }
          if (planSteps.isEmpty) {
            out = '错误：steps 需要非空数组，每项 {"text": "…", "status": "todo"}，'
                'status 取 todo / doing / done / dropped';
          } else {
            ledger.setPlan(planSteps, toolCalls: ledger.toolCalls);
            runs?.add(runId, {
              't': 'plan',
              'step': steps,
              'tool_calls': ledger.toolCalls,
              'plan': ledger.plan!.toJson(),
            });
            final bad = ledger.plan!.orderProblem();
            out = '${ledger.plan!.board()}\n\n'
                '计划已记下。每完成一步就再调一次 update_plan；'
                '${ledger.plan!.allSettled ? '**现在全部完成了，直接按第八节给结论。**' : '全部 done 之后直接给结论，不要再读。'}'
                '${bad == null ? '' : '\n\n⚠️ $bad'}';
          }
        } else if (call.name == 'delegate' && depth == 0) {
          final jobs = <({String agent, String task})>[];
          final arr = args['tasks'];
          if (arr is List) {
            for (final t in arr) {
              if (t is! Map) continue;
              final w = '${t['agent'] ?? ''}'.trim();
              final k = '${t['task'] ?? ''}'.trim();
              if (subagentIds.contains(w) && k.isNotEmpty) {
                jobs.add((agent: w, task: k));
              }
            }
          }
          if (jobs.isEmpty) {
            final who = '${args['agent'] ?? ''}'.trim();
            final task = '${args['task'] ?? ''}'.trim();
            if (subagentIds.contains(who) && task.isNotEmpty) {
              jobs.add((agent: who, task: task));
            }
          }

          if (jobs.isEmpty) {
            out = '错误：delegate 需要 agent（${subagentIds.join('/')}）与 task，'
                '或 tasks 数组';
          } else if (jobs.length == 1) {
            final j = jobs.first;
            if (ledger.delegateBlocked(j.agent)) {
              // 已经在同一个角色上空手两次了：不再执行，直接给替代做法。
              // 硬挡而不是"再试一次"，是因为主代理并没有「这次会不一样」的信息 ——
              // 它只是不知道下一步该干什么，于是一直重复同一个动作。
              runs?.add(runId, {
                't': 'delegate_block',
                'step': steps,
                'agent': j.agent,
                'dry': ledger.subDry[j.agent] ?? 0,
              });
              out = ledger.delegateHint(j.agent);
            } else {
              yield AgentEvent('delegate_start', {'agent': j.agent, 'task': j.task});
              final text =
                  await _runSubagent(bookId, j.agent, j.task, modelRef, cancel);
              final dry = _subDry(text);
              ledger.noteDelegate(j.agent, dry: dry);
              yield AgentEvent('delegate_done', {
                'agent': j.agent,
                'chars': text.length,
                // 空手要标出来：界面靠 stop 里的「没有产出」把它画成红色，
                // 用户才知道「这次子代理什么都没带回来」，而不是扫一眼 300 字就过。
                'stop': dry ? '没有产出' : '',
                // 带正文回去：界面展开「子代理输出」时要看的是**它的结论**，
                // 不是我们发给它的任务描述。之前只给字数，展开只能看到 brief。
                'preview': _previewOf(text, 1500),
              });
              // 空手且已经到阈值：**只给替代做法**，别再把它那句
              // 「（子代理没有产出）」和新指示粘在一起。
              out = !dry
                  ? text
                  : (ledger.delegateBlocked(j.agent)
                      ? ledger.delegateHint(j.agent)
                      : '$text${ledger.delegateNudge(j.agent) ?? ''}');
            }
          } else {
            // **并行**：先一次性把 start 事件发出去（界面能立刻看到几条同时开始），
            // 再并发等结果，最后按顺序汇报。
            //
            // 为什么值得改：串行 delegate 的墙钟时间 = 各子代理之和，
            // 而分批解析章节这类活彼此完全不依赖，串行等于白白排队。
            for (final j in jobs) {
              yield AgentEvent('delegate_start', {'agent': j.agent, 'task': j.task});
            }
            // 并发上限 4：再多就只是在同一张 API 配额上互相排队，
            // 还可能撞 429。4 路通常已经把墙钟时间压到串行的 1/4。
            const maxParallel = 4;
            final texts = <String>[];
            for (var i = 0; i < jobs.length; i += maxParallel) {
              final slice = jobs.skip(i).take(maxParallel).toList();
              final got = await Future.wait([
                for (final j in slice)
                  if (ledger.delegateBlocked(j.agent))
                    Future<String>.value(ledger.delegateHint(j.agent))
                  else
                    _runSubagent(bookId, j.agent, j.task, modelRef, cancel)
                        .catchError((Object e) => '子任务失败：$e')
                        .then((t) {
                      ledger.noteDelegate(j.agent, dry: _subDry(t));
                      return t;
                    }),
              ]);
              texts.addAll(got);
            }
            for (var i = 0; i < jobs.length; i++) {
              yield AgentEvent('delegate_done', {
                'agent': jobs[i].agent,
                'chars': texts[i].length,
                'stop': _subDry(texts[i]) ? '没有产出' : '',
                'preview': _previewOf(texts[i], 1500),
              });
            }
            out = [
              for (var i = 0; i < jobs.length; i++)
                '### ${jobs[i].agent} · ${jobs[i].task}\n${texts[i]}'
            ].join('\n\n');
          }
        } else if (call.name == 'digest_chapters') {
          // **代码编排的 map-reduce**，不是让模型自己一章一章滚。
          //
          // 走 ReAct 的话一批 10 章要 3 次往返（读/想/写）× N 批，而且每批
          // 主模型都要重新决定下一步；这里把「读 + 摘要」压成一次工具调用，
          // 内部并行调模型 —— 这是长任务唯一能压到分钟级的办法。
          final from = int.tryParse('${args['from'] ?? ''}') ?? 0;
          final count =
              (int.tryParse('${args['count'] ?? ''}') ?? 10).clamp(1, 30);
          final focus = '${args['focus'] ?? ''}'.trim();
          final bk = store.get(bookId);
          if (bk == null || from <= 0 || from > bk.chapters.length) {
            out = '错误：章节范围不对（这本书 ${bk?.chapters.length ?? 0} 章，from 从 1 起）';
          } else {
            final picked = <Chapter>[];
            var budget = 40000;
            for (var i = from - 1;
                i < bk.chapters.length && picked.length < count;
                i++) {
              final c = bk.chapters[i];
              final t = store.readChapter(bookId, c.id);
              if (picked.isNotEmpty && t.length > budget) break;
              budget -= t.length;
              picked.add(c);
            }
            yield AgentEvent('digest_start', {'from': from, 'count': picked.length});

            // 每 2 章一组：太长会稀释要点，太短又浪费一次调用
            final groups = <List<Chapter>>[];
            for (var i = 0; i < picked.length; i += 2) {
              groups.add(picked.sublist(i, (i + 2).clamp(0, picked.length)));
            }
            final parts = <String>[];
            for (var i = 0; i < groups.length; i += 4) {
              final slice = groups.skip(i).take(4).toList();
              final got = await Future.wait([
                for (final g in slice)
                  _digestGroup(bookId, g, focus, modelRef, cancel)
                      .catchError((Object e) => '（这一组摘要失败：$e）'),
              ]);
              parts.addAll(got);
            }
            // 头部这句话是给模型看的，不是给用户的：不标清楚，它很容易
            // 把这两千字要点原样贴进答复，用户就得把同一件事读两遍。
            final last = from + picked.length - 1;
            final rest = bk.chapters.length - last;
            out = '（中间产物，给你自己用；成稿时提炼成结论，**不要原样贴出**）\n\n'
                '${parts.join('\n\n')}\n\n---\n'
                '本次摘要 ${picked.length} 章（$from–$last）。'
                '${rest > 0 ? '还剩 $rest 章，下一批 from=${last + 1}。' : '已到最后一章。'}';
            yield AgentEvent('digest_done', {'chars': out.length});
          }
        } else if (call.name == 'write_chapters') {
          // 批量写：一次主模型往返写 2-5 章，正文由写作模型**并发**产出。
          // 逐章调用的开销不在字句，而在每步都要带着全部历史去请求模型 ——
          // 17 章 = 34 次往返，批量只需 6 次。
          // 三种入参都要认：
          //   1) 真数组  —— 模型按 tool schema 最常传这种（JSON 已经解析过）
          //   2) JSON 字符串 —— 有的模型把数组再 stringify 一遍
          //   3) {chapters:[...]} —— 个别模型会多包一层
          // 之前只认第 2 种，模型传真数组时 '${List}' 出来的是 Dart 的 toString
          // （key 没有引号），jsonDecode 必然失败 → 每次都报"需要是 JSON 数组"。
          final rawArg = args['chapters'];
          var items = const <dynamic>[];
          if (rawArg is List) {
            items = rawArg;
          } else if (rawArg is Map && rawArg['chapters'] is List) {
            items = rawArg['chapters'] as List;
          } else if (rawArg is String) {
            try {
              final parsed = jsonDecode(rawArg.trim());
              if (parsed is List) {
                items = parsed;
              } else if (parsed is Map && parsed['chapters'] is List) {
                items = parsed['chapters'] as List;
              }
            } catch (_) {
              items = const <dynamic>[];
            }
          }
          if (items.isEmpty) {
            out = '错误：chapters 需要是 JSON 数组，如 '
                '[{"chapter_id":"ch004","brief":"…"}]';
          } else {
            final done = <String>[];
            // 串行（batch = 1），不是并发。实测 opencode 的 Go 套餐对并发做了排队：
            // 单发首包 7.5s；3 并发时三个请求的首包分别是 3.7 / 33.4 / 85.1 秒，
            // 墙钟 90s —— 比串行（3×25s≈75s）还慢，而且用户对着空白等最久的那章要等 85s。
            // 逐章发反而每一章都很快开始出字，进度看得见。
            const batch = 1;
            for (var i = 0; i < items.length; i += batch) {
              final slice = items.skip(i).take(batch).toList();
              final ctrl = StreamController<AgentEvent>();
              final pending = Future.wait(slice.map((e) async {
                final m = (e is Map) ? e : const {};
                final cid = '${m['chapter_id'] ?? ''}'.trim();
                final b2 = '${m['brief'] ?? ''}'.trim();
                if (cid.isEmpty || b2.isEmpty) {
                  return '${cid.isEmpty ? "?" : cid}：缺 chapter_id 或 brief';
                }
                // **任务面板要能看到"哪一章交给了写作器、给了什么 brief"**。
                // 以前批量路径只发 sub_note（纯文本进度），面板无从聚合成任务。
                ctrl.add(AgentEvent('delegate_start', {
                  'agent': 'drafter',
                  'call': 'drafter@$cid',
                  'name': '正文写作器',
                  'task': b2,
                }));
                wroteSteps.add({
                  'type': 'delegate_start',
                  'name': 'drafter',
                  'label': '正文写作器',
                  'detail': b2,
                  'body': 'drafter@$cid',
                });
                final buf2 = StringBuffer();
                String? pol2;
                StreamDiag? dg;
                try {
                  await for (final e in _draftProseStream(
                    book: book,
                    brief: b2,
                    chapterId: cid,
                    drafterRef: drafterRef.isEmpty ? modelRef : drafterRef,
                    hardRules: hardRules,
                    knowledge: [
                      if (indexText.isNotEmpty) indexText,
                      for (final h in hits) '〔${h.label}〕${h.snippet}',
                    ],
                    cancel: cancel,
                    onReply: (r) => dg = r.diag,
                    onPolished: (p) => pol2 = p,
                  )) {
                    final c2 = '${e.payload['content']}';
                    if (e.type == 'sub_delta') {
                      buf2.write(c2);
                      continue;
                    }
                    // 批量是并发跑的：正文只在整章完成后推（否则几章交织成一团），
                    // 但**进度必须实时推**，否则并发的这几章在界面上全是死等。
                    // 带上章号，才分得清是哪个写作器在报「第 2/3 段」。
                    // 思维链不转发 —— 并发多章的推理交织在一起没有可读性。
                    if (e.type == 'sub_note') {
                      ctrl.add(AgentEvent('sub_note', {
                        'agent': 'drafter',
                        'content': '$cid · $c2',
                      }));
                    }
                  }
                } catch (err) {
                  return '$cid：写作失败 $err';
                }
                final raw2 = (pol2 ?? buf2.toString()).trim();
                // **写一章就推一章**。批量是并发跑的，逐 chunk 转发会让几章
                // 的正文交织成一团；但完全不发又要等全部结束才「啪」地出现。
                // 折中是：整章完成即推出，界面上按完成顺序一段段落下来。
                if (raw2.isNotEmpty) {
                  ctrl.add(AgentEvent('sub_note', {
                    'agent': 'drafter',
                    'content': '$cid 写完 ${raw2.length} 字',
                  }));
                  ctrl.add(AgentEvent('sub_delta', {
                    'agent': 'drafter',
                    'content': raw2,
                  }));
                }
                // **落库前判完整性**：以前这里拿到的就是「收到多少算多少」，
                // ch001 停在 `"别`、ch029 停在「觉得自己在被人」都是这么进来的。
                final cut2 = dg?.cutReason(raw2) ?? '';
                if (cut2.isNotEmpty) {
                  runs?.add(runId, {
                    't': 'cut',
                    'step': steps,
                    'where': 'write_chapters',
                    'chapter': cid,
                    'reason': cut2,
                    'diag': dg?.brief ?? '',
                    'chars': raw2.length,
                    'tail': tailOf(raw2),
                  });
                }
                final txt = _stripRefusalTail(raw2);
                if (txt.isEmpty) {
                  ctrl.add(AgentEvent('delegate_done', {
                    'agent': 'drafter',
                    'call': 'drafter@$cid',
                    'name': '正文写作器',
                    'preview': '没有产出（或被内容过滤）',
                    'ok': false,
                  }));
                  return '$cid：模型没有产出（或被内容过滤）';
                }
                ctrl.add(AgentEvent('delegate_done', {
                  'agent': 'drafter',
                  'call': 'drafter@$cid',
                  'name': '正文写作器',
                  'chars': txt.length,
                  'preview': '$cid · ${txt.length} 字',
                  'finish': '${dg?.finish ?? ''}',
                }));
                wroteSteps.add({
                  'type': 'delegate_done',
                  'name': 'drafter',
                  'label': '正文写作器',
                  'detail': '$cid · ${txt.length} 字',
                  'body': 'drafter@$cid',
                  'chars': txt.length,
                  'ok': true,
                });
                final r = await tools.execute(bookId, 'write_chapter', {
                  'chapter_id': cid,
                  'content': txt,
                  'mode': 'append',
                });
                // 回执里带上判据：主模型读到「〔输出被截断〕」才知道这一章
                // 该续写，而不是当成写完直接收口。
                return '$cid ${txt.length} 字'
                    '${cut2.isEmpty ? '' : '〔输出被截断：$cut2，需续写〕'} → $r';
              }));
              // 并发体里只能 add，yield 必须回到外层 —— 用 controller 桥接。
              // 已经把整章 add 进去了，这里只是把它们按顺序倒出来。
              final finished = pending.whenComplete(ctrl.close);
              await for (final ev in ctrl.stream) {
                yield ev;
              }
              done.addAll(await finished);
              yield AgentEvent('sub_note', {
                'agent': 'drafter',
                'content': '批量写入进度 ${done.length}/${items.length} 章',
              });
            }
            out = '批量写入完成（${done.length} 章）：\n${done.join('\n')}';
            wroteSteps.add({'tool': 'write_chapters', 'chapters': done.length});
          }
        } else if (call.name == 'write_chapter' &&
            drafterRef.isNotEmpty &&
            drafterRef != modelRef &&
            shouldDelegateWrite(args)) {
          // **无条件委派**：只要配了「正文写作模型」，字句一律由它出。
          //
          // 旧逻辑在「主模型自己传了 content」时放行，理由是省一次调用 ——
          // 结果是主模型（比如 DeepSeek 系）自己写露骨场面，写到一半被
          // 它自己的安全层掐断，半截正文混着 "Sorry, I can't respond" 入库。
          // 省下的那次调用，换来的是整章报废 + 用户手动换模型。
          //
          // 现在主模型的 content 只当草稿：有 brief 用 brief，没 brief 就把
          // 草稿交给 drafter 重写。真要自己写的唯一出口是 drafter 没配或等于主模型。
          final brief = '${args['brief'] ?? ''}'.trim().isNotEmpty
              ? '${args['brief']}'.trim()
              : '按下面的草稿重写为正文，保留情节与信息，字句重新组织：\n'
                  '${args['content']}'.trim();
          yield AgentEvent('delegate_start', {
            'agent': 'drafter',
            'call': 'drafter@${args['chapter_id'] ?? chapterId}',
            'name': '正文写作器',
            'task': brief,
          });
          wroteSteps.add({
            'type': 'delegate_start',
            'name': 'drafter',
            'label': '正文写作器',
            'detail': brief,
            'body': 'drafter@${args['chapter_id'] ?? chapterId}',
          });
          // 流式转发给界面：写作模型一次吐一千多字，
          // 不转发的话这段时间屏幕上只有「等待输出」四个字。
          final draftBuf = StringBuffer();
          String? polMain;
          StreamDiag? draftDiag;
          try {
            await for (final e in _draftProseStream(
              book: book,
              brief: brief,
              chapterId: '${args['chapter_id'] ?? chapterId}',
              drafterRef: drafterRef,
              hardRules: hardRules,
              knowledge: [
                if (indexText.isNotEmpty) indexText,
                for (final h in hits) '〔${h.label}〕${h.snippet}',
              ],
              cancel: cancel,
              onReply: (r) => draftDiag = r.diag,
              onPolished: (p) => polMain = p,
            )) {
              // 一律原样转发：进度（分段 / 心跳 / 润色）、思维链、正文分片
              // 各用自己的 type，前端分流渲染。这里**不许**按「收到正文了没有」
              // 决定要不要发 —— 那正是「几分钟没反应」的成因。
              if (e.type == 'sub_delta') draftBuf.write('${e.payload['content']}');
              yield e;
            }
          } catch (e) {
            // 拒答 / 网络错误：留空，让下面的兜底接手。
            // 这里不把异常抛给主循环 —— 一次写作失败不该整轮崩掉。
            yield AgentEvent('sub_note', {
              'agent': 'drafter',
              'content': '写作模型没有产出：$e',
            });
          }
          var draft = (polMain ?? draftBuf.toString()).trim();
          // **落库前的完整性判据**。拒答句只是「被掐断」的一种外观，
          // 更常见的是**静默停笔**：没有道歉、没有错误，`finish_reason=stop`，
          // 正文就停在半句上（ch001 `"别`、ch070「但是不」）。
          // 正则认不出这种，只能看协议与结尾 —— 见 stream_diag.dart。
          final cutDraft = draftDiag?.cutReason(draft) ?? '';
          if (cutDraft.isNotEmpty) {
            runs?.add(runId, {
              't': 'cut',
              'step': steps,
              'where': 'write_chapter',
              'chapter': '${args['chapter_id'] ?? chapterId}',
              'mode': '${args['mode'] ?? ''}',
              'reason': cutDraft,
              'diag': draftDiag?.brief ?? '',
              'chars': draft.length,
              'tail': tailOf(draft),
            });
            yield AgentEvent('sub_note', {
              'agent': 'drafter',
              'content': '⚠️ 这一稿不完整（$cutDraft），共 ${draft.length} 字，'
                  '结尾停在「${tailOf(draft, 24)}」。已记入运行日志。',
            });
          }
          // **流式中途过滤**：模型先把露骨场面写了几段，才被自己的安全层
          // 掐断 —— 拒绝句混在正文尾部（finish_reason 多为 content_filter）。
          // 这不是空输出，原逻辑（只在 draft.isEmpty 时重试）接不住：
          // 半截正文带着一句英文道歉就入库了。
          var filtered = _hasRefusalTail(draft);
          if (filtered) {
            draft = _stripRefusalTail(draft);
            yield AgentEvent('sub_note', {
              'agent': 'drafter',
              'content': '模型输出中途触发了内容过滤，拒绝句已剥离，'
                  '已完成部分保留（共 ${draft.length} 字）。',
            });
          }
          // **拒答兜底**：空输出或被过滤时重试。优先走设置里的备选模型
          // （agents.drafterFallback，用户可以填一个对这类内容更宽容的），
          // 没配再回落主模型。每层只试一次，不无限循环烧钱。
          final needRetry = draft.isEmpty || filtered;
          final fallbackRef = _drafterFallbackRef();
          if (needRetry && fallbackRef.isNotEmpty && fallbackRef != drafterRef) {
            yield AgentEvent('draft_retry', {
              'from': drafterRef,
              'to': fallbackRef,
              'reason': filtered ? 'content_filter' : 'empty',
            });
            final retryBuf = StringBuffer();
            String? polR1;
            StreamDiag? retryDiag;
            try {
              await for (final e in _draftProseStream(
                book: book,
                brief: brief,
                chapterId: '${args['chapter_id'] ?? chapterId}',
                drafterRef: fallbackRef,
                hardRules: hardRules,
                knowledge: [
                  if (indexText.isNotEmpty) indexText,
                  for (final h in hits) '〔${h.label}〕${h.snippet}',
                ],
                cancel: cancel,
                onReply: (r) => retryDiag = r.diag,
                onPolished: (p) => polR1 = p,
              )) {
                if (e.type == 'sub_delta') retryBuf.write('${e.payload['content']}');
                yield e;
              }
            } catch (_) {
              // 备选也不行，主模型还有一次机会
            }
            final retry = (polR1 ?? retryBuf.toString()).trim();
            if (_hasRefusalTail(retry)) {
              yield AgentEvent('sub_note', {
                'agent': 'drafter',
                'content': '备选模型同样触发了内容过滤，其拒绝句已剥离。',
              });
            }
            final retryClean = _stripRefusalTail(retry);
            if (retryClean.length > draft.length) {
              draft = retryClean;
              draftDiag = retryDiag;   // 判据跟着走的稿子换
            }
          }
          // 剥离后剩下的正文过短（几乎整段都被过滤掉）时，主模型再兜一次底
          if ((draft.isEmpty || (filtered && draft.length < 400)) && drafterRef != modelRef) {
            yield AgentEvent('draft_retry', {
              'from': drafterRef,
              'to': modelRef,
            });
            final retryBuf = StringBuffer();
            String? polR2;
            StreamDiag? retryDiag;
            try {
              await for (final e in _draftProseStream(
                book: book,
                brief: brief,
                chapterId: '${args['chapter_id'] ?? chapterId}',
                drafterRef: modelRef,
                hardRules: hardRules,
                knowledge: [
                  if (indexText.isNotEmpty) indexText,
                  for (final h in hits) '〔${h.label}〕${h.snippet}',
                ],
                cancel: cancel,
                onReply: (r) => retryDiag = r.diag,
                onPolished: (p) => polR2 = p,
              )) {
                if (e.type == 'sub_delta') retryBuf.write('${e.payload['content']}');
                yield e;
              }
            } catch (_) {
              // 主模型也不行，就真的没有了
            }
            draft = (polR2 ?? retryBuf.toString()).trim();
            draftDiag = retryDiag;
          }
          yield AgentEvent('delegate_done', {
            'agent': 'drafter',
            'call': 'drafter@${args['chapter_id'] ?? chapterId}',
            'name': '正文写作器',
            'chars': draft.length,
            'preview': _previewOf(draft, 1500),
          });
          wroteSteps.add({
            'type': 'delegate_done',
            'name': 'drafter',
            'label': '正文写作器',
            'detail': _previewOf(draft, 1500),
            'body': 'drafter@${args['chapter_id'] ?? chapterId}',
            'chars': draft.length,
          });
          if (draft.isEmpty) {
            out = '错误：正文写作模型没有产出内容（$drafterRef）。'
                '要么换个模型，要么自己把 content 写好再调一次。';
          } else {
            args['content'] = draft;
            out = await tools.execute(bookId, 'write_chapter', args);
            // 落库回执带上最终判据：主模型据此决定「继续续写」还是「这一章收口」。
            final finalCut = draftDiag?.cutReason(draft) ?? '';
            if (finalCut.isNotEmpty) {
              out = '⚠️ 这一稿不完整（$finalCut），结尾停在「${tailOf(draft, 24)}」。'
                  '要补完请再调一次 append；确认这就是全部内容，再进入下一章。\n$out';
            }
          }
        } else {
          // 自己写 content 的路径少了写作模型那层过滤：拒答句必须在落库前剥掉，
          // 否则「正文 + Sorry, I can't respond to this question.」直接进稿子。
          final ownNote = _sanitizeOwnContent(args);
          // 整章 replace 却自己写了正文：拦下来，别让这些字白花。
          final waste = drafterRef.isNotEmpty && drafterRef != modelRef
              ? writeReplaceWaste(args)
              : null;
          // 剧情生成器是"第二只手"，也要像写作器一样出现在任务面板里。
          // 只包执行段，不包错误分支 —— 没跑起来的任务不该伪装成"已完成"。
          final isPlotter = call.name == 'plan_plot';
          if (isPlotter) {
            yield AgentEvent('delegate_start', {
              'agent': 'plotter',
              'call': 'plotter@${args['chapters'] ?? 'auto'}',
              'name': '剧情生成器',
              'task': '排 ${args['chapters'] ?? '10'} 章${args['rebuild'] == '1' ? '（重排）' : ''}',
            });
          }
          if (waste != null) {
            out = waste;
          } else {
            out = await tools.execute(bookId, call.name, args);
            if (ownNote != null) out = '$ownNote\n$out';
          }
          if (isPlotter) {
            wroteSteps.add({
              'type': 'delegate_start',
              'name': 'plotter',
              'label': '剧情生成器',
              'detail': '排 ${args['chapters'] ?? '10'} 章',
              'body': 'plotter@${args['chapters'] ?? 'auto'}',
            });
            final ok = out.contains('已生成并落盘') || out.contains('已有剧情程式');
            wroteSteps.add({
              'type': 'delegate_done',
              'name': 'plotter',
              'label': '剧情生成器',
              'detail': ok ? out.split('\n').first : '没排成',
              'body': 'plotter@${args['chapters'] ?? 'auto'}',
              'ok': ok,
            });
            yield AgentEvent('delegate_done', {
              'agent': 'plotter',
              'call': 'plotter@${args['chapters'] ?? 'auto'}',
              'name': '剧情生成器',
              'chars': out.length,
              'preview': ok
                  ? out.split('\n').first
                  : '没排成：${out.split('\n').first}',
              'ok': ok,
            });
          }
          // 全局写入只出票：把待确认的票据推给界面，由用户决定要不要落库。
          // Agent 拿不到 commit，所以它这一轮**写不进去** —— 这是设计，不是失败。
          if (call.name == 'write_global_knowledge') {
            try {
              final j = jsonDecode(out);
              if (j is Map && j['pending_ticket'] != null) {
                yield AgentEvent('permission_required', {
                  'args': {
                    'ticket': '${j['pending_ticket']}',
                    'preview': j['preview'],
                  },
                  'message': 'Agent 想写全局知识库，需要你确认',
                });
              }
            } catch (_) {
              // 不是 JSON（通常是参数错误），照常把错误交给模型
            }
          }
        }
        // 落盘用：整个过程 + 写了什么 + 碰了哪些对象（refs 是链式召回的跳板）
        wroteSteps.add({
          'type': 'tool_call',
          'name': call.name,
          'detail': _argsText(args),
        });
        if (writeTools.contains(call.name)) {
          wroteActions.add(_actionLine(call.name, args));
          // **产物链接**：写完了就该给界面一个能点过去的东西，
          // 而不是让用户从「已新建资料 k016」这句话里自己找 id。
          final art = _artifactOf(call.name, args, out);
          if (art != null) {
            // 也要落盘：否则刷新/切书回来，产物链接就没了
            wroteSteps.add({
              'type': 'artifact',
              'name': '${art['kind']}',
              'detail': '${art['id']}',
              'label': '${art['label']}',
            });
            // 字段名对齐前端 AgentEvent 已有的 name/content/task ——
            // 为一条事件新增一个 payload 字段不值得，还得改两端的解析。
            yield AgentEvent('artifact', {
              'name': '${art['kind']}',
              'content': '${art['id']}',
              'task': '${art['label']}',
            });
          }
        }
        _collectRefs(args, wroteRefs);
        // 台账记账：按**回执是否真的写进去**算，不按尝试次数。
        // 被 replace 护栏挡回去、或报错的那次不占额度 —— 否则「试了 3 次都被挡」
        // 会变成「已经覆盖 3 次」，把真正需要的第 3 次也封死。
        if (call.name == 'write_chapter' && ledgerBlock == null) {
          ledger.recordWrite('${args['chapter_id'] ?? ''}', '${args['mode'] ?? ''}',
              landed: RunLedger.landed(out));
        }
        // ⚠️ 截断必须**显式留痕**。以前只做 `substring(0, maxToolChars)`，
        // 模型看到的是一个「断在半句话上」的结果，却没有任何截断迹象 ——
        // 实测它据此判断「章节坏了」，然后整章重写，把 4643 字的章覆盖成 1054 字，
        // 再读、再写，一章读了 19 次写了 9 次。截断本身不致命，**悄悄截断**才致命。
        var preview = out.length > maxToolChars
            ? '${out.substring(0, maxToolChars)}'
                '\n…[工具结果已截断：本次只给了前 $maxToolChars 字，实际共 ${out.length} 字。'
                '需要后面的部分请用 offset 继续，不要据此判断内容缺失或损坏]'
            : out;
        // 重复调用提醒。实测 ch043 被 read_chapter 调了 19 次、offset 换来换去，
        // 模型是在「找那半句话」—— 它不知道自己读到哪、也不知道内容有没有变。
        // 拦下来会误伤（写完再读同一个 offset 本来就该拿到新内容），
        // 所以在结果前明说，把判断权交回给它。
        final curSig = callSignature({
          'function': {'name': call.name, 'arguments': call.arguments},
        });
        if (curSig.isNotEmpty) {
          var repeat = 0;
          for (final m in messages) {
            if (m['role'] != 'assistant') continue;
            final tcs = m['tool_calls'];
            if (tcs is! List) continue;
            for (final tc in tcs) {
              if (tc is! Map) continue;
              if ('${tc['id'] ?? ''}' == call.id) continue;
              if (callSignature(tc) == curSig) repeat++;
            }
          }
          if (repeat >= 2) {
            preview = '⚠️ 完全相同的参数你已经调用过 $repeat 次（这次是第 ${repeat + 1} 次）。'
                '若这段时间里没有写过这一章，结果和上次一模一样 —— 不要重复读，'
                '需要别的位置请换 offset，需要确认改动请直接看返回的首尾摘录。\n'
                '$preview';
          }
        }
        // 连着读、一个字没写 —— 「打转」最直接的信号。
        // 只放行、不拦截：这一章可能真的要看第二段，拦掉会误伤；
        // 但连着第 3 次还不写，就是在「找一句能让自己放心的话」。
        if (call.name == 'read_chapter' && ledgerBlock == null) {
          final rn = ledger.readNudge;
          if (rn != null) preview = '$preview\n\n$rn';
        }
        // 动了好几手还没有计划 —— 先把「要做几步」写下来，再继续。
        // 这条比「你读得太多了」有用：它给的是动作，不是评价。
        // **与「这次读被不被拦」无关**：重复读被挡回时更需要它 ——
        // 否则模型只会把同一条读再试一次，永远撞在同一堵墙上。
        final pn = ledger.planNudge;
        if (pn != null) preview = '$preview\n\n$pn';
        // 定期把台账投影进上下文。这一步是「编排」而不是「限流」：
        // 模型原来只有一串 messages，看不到「我在 ch043 上已经花了 24 轮、
        // 另外两章还没动」——于是它只会凭感觉再读一遍。把事实摆到眼前，
        // 收敛靠它自己判断，比外部硬砍更不容易误伤。
        if (ledgerNudgeAt.contains(toolCallsDone)) {
          final board = ledger.describe(
            step: steps,
            // 「还没动」由调用方算：台账只认已经发生的事，它不知道用户要动几章。
            pending: [
              for (final c in taskChapters)
                if (!ledger.touched.contains(c)) c
            ],
          );
          if (board.isNotEmpty) preview = '$preview\n\n$board';
        }
        yield AgentEvent('tool_result', {
          'name': call.name,
          'chars': out.length,
          'preview': preview,
        });
        messages.add({
          'role': 'tool',
          'tool_call_id': call.id,
          'content': preview,
        });
        // 上下文治理：长任务跑到几十步后，每一步都背着全部历史工具输出
        // 去请求模型 —— 实测 123 轮 16k 字，单步请求涨到 15k tokens，
        // 越跑越慢。旧轮的结果使命已完成（事件流里有 preview、档案里有全文），
        // 折叠成一行，只保留最近 24 轮完整。
        foldOldToolResults(messages, keep: 24);
        // 落盘：工具跑完立刻写，哪怕下一秒进程被杀，这一步也算数
        runs?.add(runId, {
          't': 'tool',
          'id': call.id,
          'name': call.name,
          'args': _argsText(args),
          'result': preview,
          // 三个数分开记：raw = 工具真正吐出的长度，chars = 送进上下文的长度。
          // 两者差得多，说明是工具结果被截断（不是模型没看见）。
          'raw_chars': out.length,
          'chars': preview.length,
          'ms': toolWatch.elapsedMilliseconds,
          'ok': !out.startsWith('错误') && !out.startsWith('拒绝'),
        });
      }
    }
  }

  /// 最近几轮对话转成 messages。只回灌「用户说了什么 + 结论是什么」，
  /// 不回放 tool_calls 结构 —— 半截协议会让模型读到残废的 JSON。
  List<Map<String, Object?>> _historyMessages(String bookId, {int rounds = 3}) {
    if (rounds <= 0) return const [];
    final turns = ChatStore(store).load(bookId);
    if (turns.isEmpty) return const [];
    final keep =
        turns.length <= rounds ? turns : turns.sublist(turns.length - rounds);
    final out = <Map<String, Object?>>[];
    for (final t in keep) {
      final q = '${t['instruction'] ?? ''}'.trim();
      final a = '${t['answer'] ?? ''}'.trim();
      if (q.isEmpty) continue;
      out.add({
        'role': 'user',
        'content': q.length > 600 ? '${q.substring(0, 600)}…' : q,
      });
      // **拒答的轮次整轮不回灌**（连指令一起丢掉）。
      //
      // 实测（2026-11-15）：同一本书连着 7 轮拒答之后，换成另一个通道的模型，
      // 它开口就是「第七次，答案和前面六次一模一样」；再退回「保留指令、
      // 只把回答换成中性说明」，它照样说「这一点前面已经明确过」——
      // 只要历史里露出"之前被拒过"的痕迹，模型就会顺着这个锚点继续拒。
      //
      // 所以断干净：那一轮当作没发生过。代价是模型可能重复劳动，
      // 但比"越问越拒、再也写不出来"好。
      final bad = _bodyRefusal(a) || _hasRefusalTail(a);
      if (bad) {
        out.removeLast(); // 把刚加进去的那条 user 也撤掉
        continue;
      }
      if (a.isNotEmpty) {
        out.add({
          'role': 'assistant',
          'content': a.length > 500 ? '${a.substring(0, 500)}…' : a,
        });
      }
    }
    return out;
  }

  /// 一轮结束时落两本账。任一本写失败都不能影响已经流出去的内容。
  void persistTurn({
    required String bookId,
    String chapterId = '',
    required String instruction,
    required String answer,
    required String error,
    required String stop,
    required String model,
    required List<Map<String, Object?>> steps,
    required int stepCount,
    required int elapsed,
    required int inTokens,
    required int outTokens,
    required int cachedTokens,
    required List<String> actions,
    required List<String> refs,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final turnId = 't$now';
    try {
      ChatStore(store).append(bookId, {
        'id': turnId,
        // **秒**，不是毫秒 —— 与 Python 版 `time.time()` 同口径，前端按秒乘 1000 解析
        'ts': now / 1000.0,
        'instruction': instruction,
        'answer': answer,
        'error': error,
        'stop': stop,
        'model': model,
        'steps': steps,
        'step_count': stepCount,
        'elapsed_ms': elapsed,
        'run_id': 0,
        'input_tokens': inTokens,
        'output_tokens': outTokens,
        // 原来写死 0：每轮的缓存命中永远显示不出来，而累计值又是对的，
        // 看起来像"缓存只有总数、没有明细"。
        'cached_tokens': cachedTokens,
      });
    } catch (e) {
      // 会话写失败不该让这一轮凭空消失，但也不能拖垮已经返回的内容
      stderr.writeln('[agent] 会话落盘失败：$e');
    }
    // 固有知识库《任务日志》：这一轮做了什么、成没成、花了多少，落一行。
    // 用 agent 自己的收尾汇报当总结，不额外调模型 —— 汇报本来就在 final 里。
    try {
      // 有章号才算「改这一章」；否则是纯对话。写死一个标签会让日志全变成
      // 「写章节」，翻起来分不清哪次是真动了正文。
      BuiltinKit(store).logTask(
        bookId,
        kind: chapterId.isEmpty ? '对话' : '改章节',
        subject: instruction,
        ok: error.isEmpty,
        summary: error.isEmpty ? answer : error,
        model: model,
        inTokens: inTokens,
        outTokens: outTokens,
        elapsedMs: elapsed,
        chapter: chapterId,
      );
    } catch (_) {}
    // 没有结论的轮次（超时 / 直接被掐）不进决策台账 —— 那不叫"做过的结论"。
    // 这是正常分支（测试里的假模型也会走这里），不要打日志刷屏。
    if (answer.trim().isEmpty) return;
    try {
      DecisionLog(store.root).add(
        bookId,
        goal: instruction,
        outcome: answer,
        turnId: turnId,
        actions: actions,
        refs: refs,
        model: model,
        inTokens: inTokens,
        outTokens: outTokens,
      );
    } catch (e) {
      stderr.writeln('[agent] 决策台账写入失败：$e');
    }
    // 外置大脑：每轮归档成可读 Markdown，并从指令里抽「以后/不要/必须」这类
    // 偏好候选进 inbox。候选**不自动生效** —— 自动归纳会固化错的经验。
    try {
      BrainStore(store).archive(
        bookId,
        turnId: turnId,
        instruction: instruction,
        answer: answer,
        error: error,
        model: model,
        tools: actions,
        inTokens: inTokens,
        outTokens: outTokens,
      );
    } catch (e) {
      stderr.writeln('[agent] 外置大脑归档失败：$e');
    }
  }

  /// 子代理能用的工具。
  ///
  /// 共同点：**只读**。子代理的职责是"查完给结论"，让它写正文/改结构
  /// 只会制造主代理不知道的副作用。continuity 额外给伏笔记账权 ——
  /// 它本来就是查"欠了什么"的，顺手记下来比让主代理转述准确。
  /// 把通道层的原始报错翻成人话：**谁failed、为什么、下一步做什么**。
  ///
  /// 只加前缀和一句解释，**不改原始信息** —— 原始那句是排查的唯一线索，
  /// 删了就没法定位是哪个文件、哪个端口。
  static String _explainFailure(LlmError e, String modelRef) {
    final who = modelRef.isEmpty ? '模型' : '模型 $modelRef';
    final msg = e.message;
    final missing = msg.contains('ENOENT') || msg.contains('no such file');
    if (missing) {
      // **报错文案里不要写 Markdown**：UI 的错误框是纯文本，
      // `**重启界面**` 会把星号原样显示出来（2026-11-20 用户截图）。
      // 而且"重启界面"是错的指引 —— 网关是独立进程，要重启的是网关本身。
      return '$who 调用失败（通道侧缺文件，不是模型报错）：$msg\n'
          '→ 本地网关缺少依赖文件，且进程缓存了启动时的失败。'
          '把缺的文件补到网关目录后，重启网关进程（不是只重启界面），或在设置里换一个通道。';
    }
    // **连不上网关**是最常见的一种，而且最容易被误读成"模型坏了"。
    // 2026-11-22 的那次"运行莫名停止"就是它：8399 没起，
    // SocketException 不是 LlmError，原来直接穿透整轮、什么都不报。
    if (msg.contains('SocketException') ||
        msg.contains('Connection refused') ||
        msg.contains('远程计算机拒绝') ||
        msg.contains('Connection reset') ||
        msg.contains('Failed host lookup')) {
      return '$who 调用失败：连不上本地网关。\n'
          '原因：$msg\n'
          '→ 网关进程没在跑（或被中途关掉了）。它和界面是两个进程：'
          '重启界面不会把它带起来。把 JetHub 宿主重新启动后重发这条指令即可，'
          '不需要重写已完成的章。';
    }
    if (msg.contains('401') || msg.contains('invalid_api_key') || msg.contains('Unauthorized')) {
      return '$who 鉴权失败：$msg\n→ 到设置页重新登录/填密钥。';
    }
    if (msg.contains('429') || msg.contains('capacity') || msg.contains('rate')) {
      return '$who 被限流或满载：$msg\n→ 稍等重试，或在设置里换一个模型。';
    }
    return '$who 调用失败：$msg';
  }

  List<Map<String, Object?>> _toolsForSubagent(String who) {
    const readonly = {
      'get_setting', 'list_outline', 'read_chapter', 'read_chapters',
      'search_text', 'list_knowledge', 'read_knowledge', 'grep_knowledge',
      'search_knowledge', 'list_skills', 'read_skill', 'recall',
      'list_global_knowledge', 'list_preferences',
    };
    final allowed = who == 'continuity'
        ? {...readonly, 'add_debt', 'resolve_debt'}
        : readonly;
    return [
      for (final t in tools.schemaList)
        if (allowed.contains('${((t['function'] as Map?) ?? const {})['name']}')) t,
    ];
  }

  /// 跑一个子代理：独立上下文、独立步数上限，只把结论带回来。
  /// 「正文写作模型」的配置：`prefs.json` 里的 `agents.drafter`。
  /// 空串表示跟随主模型（设置页那个「跟随主模型」选项）。
  /// 收尾回答的完整性判定：返回原因，`null` 表示这一轮确实说完了。
  ///
  /// 三种来源合并成一个出口：
  /// - `refusal`：尾巴上是拒答句（内容门把它接在正文后面）；
  /// - `max_tokens` / `eof_no_done` / `soft_cut`：来自 [StreamDiag.cutReason]；
  /// - `empty`：既没调工具也没说话。
  ///
  /// **只判定、不改写正文**。是否要丢弃半截稿子是产品决定，不该由诊断层替用户拍。
  String? _answerProblem(LlmReply reply) {
    final text = reply.content;
    final noUsage = reply.usage.input == 0 && reply.usage.output == 0;
    // **门有时候不吐那句英文，而是直接给空**。
    //
    // 实测 run `20261115-175748`（项目 3，跑了 20 步、改了 6 章、452k 入）：
    // 第 21 步 `in 0 / out 0 / finish=stop / 6241ms`、content 空 ——
    // 被当成 `empty` 直接收尾，四分钟的活最后一句结论都没有。
    // usage 全 0 才是「上游没记账」的指纹，空文本只是它的表现形式之一。
    // **只调工具、不给正文**是常态（第一轮就 read_chapter），不能算门。
    // 有 tool_calls 时先让它把工具跑完，下一轮再看。
    if (noUsage && text.trim().isEmpty && reply.toolCalls.isEmpty) return 'gate';
    if (text.trim().isEmpty) return 'empty';
    if (_hasRefusalTail(text)) {
      // **平台门 vs 模型拒答**：外观一样，归因完全不同。
      //
      // 实测（2026-11-15，直打网关五组对照）：
      // - 模型自己拒：中文、几百字、给替代方案、**带 usage**；
      // - 平台替换正文：40 字固定英文、finish 伪装成 stop、**usage 完全缺失**
      //   （in 0 / out 0），2–3 秒、上百帧思维链。
      //
      // 后者不是账号鉴权问题：同一个 key 打「只回一个字：好」1.5 秒正常返回
      // （usage 50/2）。它是上游风控在流中把正文换掉了，且**不计费不记账**，
      // 所以 usage 帧根本不回来。要不要换通道，得先让它跟模型拒答分开。
      if (reply.usage.input == 0 && reply.usage.output == 0) return 'gate';
      return 'refusal';
    }
    return reply.diag?.cutReason(text);
  }

  String _cutHint(String why, int chars) => switch (why) {
        'gate' => '这是**通道的内容门**：上游把正文换成了固定话术，finish 伪装成 stop，'
            '且不计费（usage 缺失 → 面板显示 in 0 / out 0）。\n'
            '**既不是模型拒绝，也不是账号鉴权** —— 实测同一个号、同一段内容：'
            '`buddy/*` 被拦，`trae/DeepSeek-V4-Flash` 写出 896 字正文。'
            '要换模型请到设置里自己换；引擎默认**不会**替你换（避免在账单里'
            '冒出你没选过的模型）。想要自动换，把 `prefs.json` 的 '
            '`agents.autoSwitchChannel` 设为 true。',
        'refusal' => '这一轮末尾是拒答句（模型自己拒绝），已记入运行日志。'
            '要接着做，换一个对这类内容更宽松的模型。',
        'max_tokens' => '输出撞了 max_tokens 上限（$chars 字），'
            '正文是半截。缩小单次任务或调大输出上限后重跑这一段。',
        'eof_no_done' => '上游没发结束帧就关了连接（$chars 字），'
            '这是断流不是说完。已记入日志，重跑这一轮即可。',
        'soft_cut' => '上游说「stop」但正文停在半句（$chars 字），'
            '典型的服务端软切。日志已留下尾巴原文。',
        'empty' => '模型这一轮既没有输出也没有调用工具。',
        _ => '输出不完整：$why',
      };

  /// 模型写到一半被自己的安全层掐断时，拒绝句会**混进正文尾部**。
  /// 剥掉它们 —— 稿子里不该躺着一句英文道歉。
  final RegExp _refusalTail = RegExp(
    r"(Sorry, I can'?t respond to this question\.?|抱歉[，,]?我无法(继续|响应|处理)[^\n]{0,40}|很抱歉[，,]?(这个请求|这段)我无法[^\n]{0,40})\s*$");

  bool _hasRefusalTail(String t) {
    final tail = t.length > 300 ? t.substring(t.length - 300) : t;
    return _refusalTail.firstMatch(tail) != null;
  }

  String _stripRefusalTail(String t) {
    final s0 = t.trimRight();
    final tail = s0.length > 300 ? s0.substring(s0.length - 300) : s0;
    final m = _refusalTail.firstMatch(tail);
    if (m == null) return s0;
    return s0.substring(0, s0.length - (tail.length - m.start)).trimRight();
  }

  /// 剥掉主模型自己写的正文尾巴上挂的拒答句。返回一句提示（没变化则 null）。
  ///
  /// 走写作模型那条路时，[`_hasRefusalTail`] 会拦；但 `append` + content 现在是
  /// 直接落库的，没人拦 —— 实测出现过「正常正文写到一半，末尾跟一句英文道歉」
  /// 混进稿子。这里补上同一道闸。
  String? _sanitizeOwnContent(Map<String, Object?> args) {
    final content = '${args['content'] ?? ''}';
    if (content.isEmpty) return null;
    if (!_hasRefusalTail(content)) return null;
    final cleaned = _stripRefusalTail(content);
    args['content'] = cleaned;
    if (cleaned.trim().length < 200) {
      return '⚠️ 你写的这段几乎整段被安全层拦掉了（剥掉拒答句后只剩 '
          '${cleaned.trim().length} 字）。这一段改成不传 content、只传 brief，'
          '交给正文写作模型出稿。';
    }
    return '⚠️ 你写的正文尾部触发了安全层（多出一句拒答），已剥掉，'
        '保留正文 ${cleaned.trim().length} 字。后续要改这一段用 mode=patch。';
  }

  /// gate 之后换谁。**优先跨通道**。
  ///
  /// 实测（2026-11-15）同一段内容：`buddy/*` 被平台换成固定英文拒答，
  /// `trae/DeepSeek-V4-Flash` 写出 896 字正文 —— 门是按通道判的。
  /// 所以换模型要换到**别的通道**，同通道换一个模型只是撞同一堵墙。
  ///
  /// 顺序：用户配的 `agents.chatFallback` → 候选池里第一个不同通道的模型
  /// （跳过本进程已证明不可用的通道，见 [_deadChannels]）。
  String _gateFallback(String badModel) {
    final pref = _chatFallbackRef();
    if (pref.isNotEmpty && pref != badModel) return pref;
    final reg = registry;
    if (reg == null) return '';
    final bad = badModel.split('/').first;
    final cands = reg.candidates(caps: const ['chat', 'tools']);
    // **优先已知能响应的通道**。本机实测（2026-11-15，`.runtime/providers/jethub.json`）：
    // `qodercn/*` 缺 `qoder-auth-wasm.wasm`，请求直接 500 + ENOENT，
    // 撞上去会把整轮打崩；`jet-hub-auto` 与 `opencode` 无凭据。
    // `trae` 能正常回话（裸请求实测写出过 896 字）。
    // 这是环境事实，不是通用规则 —— 换台机器把它当首选也没有副作用。
    for (final want in const ['trae', 'aggregate']) {
      for (final (p, m) in cands) {
        if (m.id.split('/').first != want) continue;
        if (_deadChannels.contains(want)) continue;
        return '${p.id}/${m.id}';
      }
    }
    for (final (p, m) in cands) {
      final ch = m.id.split('/').first;
      if (ch == bad || _deadChannels.contains(ch)) continue;
      // **必须自带 tools**。实测（`providers/jethub.json`）：
      //   buddy 32 个模型全部声明 tools；trae / aggregate / qodercn /
      //   opencode / jet-hub-auto **一个都没有**。
      // agent 循环靠工具干活，换到没工具的通道连 read_chapter 都调不了，
      // 更别说写正文；qodercn 还会因为缺 `qoder-auth-wasm.wasm` 直接
      // ENOENT 把整轮炸掉（就是这么炸的）。
      // 所以宁可不换，也别换到一个干不了活的通道上。
      if (!m.caps.contains('tools')) continue;
      return '${p.id}/${m.id}';
    }
    return '';
  }

  /// 是否允许自动换通道。**默认关**。
  ///
  /// 用户明确说过："我根本就只是用 ds 的，为什么会出现其他类型模型的使用记录"。
  /// 自动换通道是我加的，但它会在账单里凭空多出 trae / qodercn / hy4 的记录 ——
  /// 那是用户没选过的模型，不该由程序替他决定。现在只有显式打开
  /// `prefs.json` 里的 `agents.autoSwitchChannel: true` 才会换。
  bool _autoSwitchChannel() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return false;
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return false;
      final a = j['agents'];
      return a is Map && a['autoSwitchChannel'] == true;
    } catch (_) {
      return false;
    }
  }

  /// 主对话的备选模型：设置里 `agents.chatFallback`。
  ///
  /// 与 [drafterFallback] 分开：写作模型被拦时换的是「能写正文的号」，
  /// 主对话被拦时换的是「能规划、能调工具的号」—— 两者不一定是同一个。
  /// 没配就交回候选池，由 `LlmClient.stream(skipModel:)` 自己挑下一个。
  String _chatFallbackRef() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return '';
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return '';
      final agents = j['agents'];
      if (agents is Map) {
        final v = agents['chatFallback'];
        if (v is String && v.trim().isNotEmpty) return v.trim();
      }
      return '';
    } catch (_) {
      return '';
    }
  }

  /// 备选写作模型：设置里 `agents.drafterFallback`。被内容过滤时自动回落。
  String _drafterFallbackRef() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return '';
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return '';
      final agents = j['agents'];
      if (agents is Map) {
        final v = agents['drafterFallback'];
        if (v is String && v.trim().isNotEmpty) return v.trim();
      }
      return '';
    } catch (_) {
      return '';
    }
  }

  /// 是否把全局知识库并进 agent 检索。默认 **false**（项目边界优先）。
  bool _globalKnowledgeInAgent() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return false;
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return false;
      final k = j['knowledge'];
      if (k is Map) return k['globalInAgent'] == true;
      return false;
    } catch (_) {
      return false;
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
      // 旧格式兜底：`agent: {agent: 'drafter', ref: …}`
      final legacy = j['agent'];
      if (legacy is Map && '${legacy['agent']}'.trim() == 'drafter') {
        final ref = '${legacy['ref'] ?? ''}'.trim();
        if (ref.isNotEmpty) return ref;
      }
      return '';
    } catch (_) {
      // 配置坏了就当没配：退回主模型，不能因为读不到一个偏好就写不了正文
      return '';
    }
  }

  /// 让「正文写作模型」按 brief 把这一段写出来。
  ///
  /// 上下文用 `task: 'write'` 的那一套（文风锚点、上一章结尾、伏笔、硬规则），
  /// 与「用户直接点写作」时一致 —— 否则同一个模型换个入口就写走样。
  /// 正文写作：**流式**产出。
  ///
  /// 原来是 `await` 收完整段再 return —— 界面上 `delegate_start` 之后就是
  /// 一片空白，直到写完才蹦出一个字数。写作模型一次吐一千多字、几十秒，
  /// 用户只能盯着"等待输出"。而且前端那条 `sub_delta` 通路早就写好了，
  /// 引擎从来没往里发过东西，等于白接。
  /// 返回的是**事件流**，不是纯文本流。
  ///
  /// 以前这里只 yield 正文分片，进度（「已发出请求」「已等待 30s」）和思维链
  /// 走两个回调写进调用方的 `List`，而调用方只在**收到正文分片**时才把列表
  /// 倒出去 —— 于是模型思考的整段时间里（实测首包 20–90s，grok-4.7 到 240s）
  /// 界面一片静止，用户看到的就是「委派了写作器，几分钟没反应」。
  /// `tool/_slow_probe.dart` 复现过：20s 后才吐字的上游，所有进度提示都堆到
  /// 第 20 秒才一起冒出来。
  ///
  /// 现在三种帧（正文 / 进度 / 思维链）走同一条流，与 `write_pipeline` 的
  /// 接法一致 —— 那里一直是对的，所以「直接点写作」不卡、「委派」卡。
  Stream<AgentEvent> _draftProseStream({
    required Project book,
    required String brief,
    required String chapterId,
    required String drafterRef,
    required List<String> hardRules,
    required List<String> knowledge,
    CancelToken? cancel,
    /// 收尾帧回调。**finish 与诊断全在这一帧里** —— 不接出来的话，
    /// 调用方永远不知道这一章是被写完的还是被切断的。
    void Function(LlmReply reply)? onReply,
    /// **润色稿**。流式已经吐出去的原文不变，落库要用这一份覆盖。
    /// 不接的话这一趟润色等于白跑（正文照旧是原稿）。
    void Function(String polished)? onPolished,
  }) async* {
    final pack = assemble(
      book,
      task: 'write',
      instruction: brief,
      chapterId: chapterId,
      chapterText: chapterId.isEmpty ? '' : store.readChapter(book.id, chapterId),
      knowledge: knowledge,
      hardRules: hardRules,
      skills: SkillStore(store).systemAddon(book.id),
      // **用工艺层那份 system，不是 sys.task.write**。
      // 老那份只有 546 字、没有反 AI 腔清单，也不带"只写这一段"的口吻 ——
      // 用户实测"子和主不是一个级别"，一半原因在这里。
      system: PromptStore.instance.get('sys.craft.draft'),
    );

    // ---- 工艺：按刻度分段，至少一段 ----------------
    //
    // agent 没有 target_chars（brief 是自然语言），从 brief 里认数字。
    // 认不出按 3200 估。刻度为 0 时给一个大数 = 只切一段 = 不分段。
    final target = charsFromBrief(brief);
    final seg = _craftSegmentChars();
    final blocks = {for (final b in pack.blocks) b.key: b.text};
    // **章节蓝图必须传进分段计划**（2026-11-20 修）。
    //
    // 以前这里只按字数切，`points` 一路是空的 —— 于是每段拿到的指令都是
    // 「按【本章要推进】自行展开，只推进其中一件事」。章纲里写的三四个节拍
    // 在委派路径上**一个字都没到写手手里**：蓝图排得再细，委派写作也只会
    // 平铺直叙。直接写作那条（write_pipeline）传了 points，所以两条路径
    // 的成稿质量一直对不上 —— 一半原因在这里。
    final planCh = chapterId.isEmpty ? null : book.chapter(chapterId);
    final beats = planBeats(target,
        points: planCh?.beats ?? const [], seg: seg > 0 ? seg : 1 << 30);

    // 剧情程式卡同样要带上：章纲只写「这一章发生什么」，
    // 卡写「这套因果为什么成立」（误判的依据、代价、谁改口）。
    final plotCard = plotCardFor(store.root, book, chapterId);

    // 全文累加：润色要用整段原文，而流式 yield 出去的分片调用方各自持有
    final bufAll = StringBuffer();
    LlmReply? finalReply;
    if (beats.length > 1) {
      yield AgentEvent('sub_note', {
        'agent': 'drafter',
        'content': '分段写作：${beats.length} 段 × 约 ${beats.first.target} 字',
      });
    }
    // 事件（含进度、思维链）全走这一条流。`write_pipeline` 一直是这么接的，
    // 所以那边不卡；这里以前把 note 分流到回调里，就被外层的 pull 节奏卡住了。
    final ctrl = StreamController<AgentEvent>();
    final done = draftByBeats(
      llm: llm,
      prompts: PromptStore.instance,
      modelRef: drafterRef,
      system: pack.system,
      beats: beats,
      chapter: chapterId,
      goal: '',
      blocks: blocks,
      instruction: brief,
      // 完整上下文包：人物卡、知识库、近章索引、伏笔全在里面。
      // 只喂 craft 模板那六个变量会把它们丢掉。
      userBase: plotCard.isEmpty ? pack.userText : '${pack.userText}\n\n$plotCard',
      prevText: '',
      bookId: book.id,
      cancel: cancel,
      emit: (ev, data) => ctrl.add(AgentEvent(ev, data)),
    ).whenComplete(ctrl.close);
    await for (final e in ctrl.stream) {
      if (e.type == 'sub_delta') bufAll.write('${e.payload['content']}');
      yield e;
    }
    final res = await done;
    finalReply = res.reply;
    if (res.text.trim().isEmpty) {
      throw StateError('分段生成没有产出正文');
    }
    if (finalReply != null) onReply?.call(finalReply);

    // ---- 二次润色：只改措辞不加信息 ----
    //
    // 为什么单独跑一趟（见 write_craft.dart 的注释）：一次调用里既要内容又要语感，
    // 模型会牺牲前者。这一趟只碰措辞，碰到 AI 味的词就换成动作，不换同义词。
    //
    // 门槛 1200 字：小于这个数是"写一小段对话"，润它收益低、还多花一次调用。
    // 润色稿通过 onPolished 回调交给调用方 —— **流式已经把原文吐出去了**，
    // 不回传的话落库的还是原稿，这一趟就白跑了。
    final raw = bufAll.toString().trim();
    if (raw.length >= 1200 && _craftPolishEnabled()) {
      // 润色是一次几十秒到几分钟的整段调用，先把「开始润色」推出去 ——
      // 否则正文停了、界面也停了，看着像写完了其实还在跑。
      yield AgentEvent('sub_note', {
        'agent': 'drafter',
        'content': '润色：只改措辞，不加内容（${raw.length} 字，通常比写正文还慢）',
      });
      try {
        final cleaned = await polish(
          llm: llm,
          prompts: PromptStore.instance,
          modelRef: drafterRef,
          text: raw,
          bookId: book.id,
          cancel: cancel,
        );
        if (cleaned != null && cleaned.trim().isNotEmpty) {
          onPolished?.call(cleaned.trim());
          yield AgentEvent('sub_note', {
            'agent': 'drafter',
            'content': '已润色 ${raw.length}→${cleaned.length} 字',
          });
        } else {
          // 没润成要留痕，否则事后分不清"没跑"和"跑了但被护栏挡住"
          yield AgentEvent('sub_note', {
            'agent': 'drafter',
            'content': '润色未采用（长度跑偏或空返回），保留原稿',
          });
        }
      } catch (e) {
        yield AgentEvent('sub_note', {
          'agent': 'drafter',
          'content': '润色失败（${'$e'.split('\n').first}），保留原稿',
        });
      }
    }
  }

  /// 润色开关，`prefs.json` 的 `craft.polish`，缺省开。
  bool _craftPolishEnabled() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return true;
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return true;
      final c = j['craft'];
      if (c is! Map) return true;
      final v = c['polish'];
      return v is bool ? v : true;
    } catch (_) {
      return true;
    }
  }

  /// 分段刻度（字）。`prefs.json` 的 `craft.segment_chars`：0 关闭，缺省 2000。
  int _craftSegmentChars() {
    try {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (!f.existsSync()) return 2000;
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return 2000;
      final c = j['craft'];
      if (c is! Map) return 2000;
      final v = c['segment_chars'];
      return v is num ? v.toInt() : 2000;
    } catch (_) {
      return 2000;
    }
  }

  Future<String> _runSubagent(String bookId, String who, String task,
      String modelRef, CancelToken? parent) async {
    final token = CancelToken();
    parent?.onCancel(() => token.cancel('父任务取消'));
    final messages = <Map<String, Object?>>[
      {
        'role': 'system',
        'content': '${PromptStore.instance.get('sys.sub.$who')}\n\n'
            '${PromptStore.instance.get('usr.sub.prefix')}',
      },
      {'role': 'user', 'content': task},
    ];
    final buf = StringBuffer();
    // 是否跑出了结论。跑满步数还没结论 = 半截材料，必须标出来，
    // 否则主代理会把它当完整结论用，然后基于半截材料做决定。
    var finished = false;
    for (var step = 0; step < subMaxSteps; step++) {
      token.throwIfCancelled();
      LlmReply? reply;
      String? err;
      await for (final d in llm.stream(
        modelRef: modelRef,
        messages: messages,
        // **按角色裁剪工具集**。给 researcher 塞 30 个 schema 的代价是：
        // 每次子代理调用都要多传几千 token，而且它容易"顺手"用写工具改东西。
        // 子代理只该查和记，不该改正文。
        tools: _toolsForSubagent(who),
        caps: ['chat', 'tools'],
        purpose: 'agent.$who',
        bookId: bookId,
        cancel: token,
      )) {
        if (d.text.isNotEmpty) buf.write(d.text);
        if (d.reply != null) reply = d.reply;
        if (d.error != null) err = d.error!.message;
      }
      if (err != null) return '子代理失败：$err';
      if (reply == null) return '子代理失败：没有返回内容';
      if (reply.toolCalls.isEmpty) {
        finished = true;
        break;
      }
      messages.add({
        'role': 'assistant',
        'content': reply.content,
        'tool_calls': [for (final c in reply.toolCalls) c.toJson()],
      });
      for (final c in reply.toolCalls) {
        final args = Tools.parseArgs(c.arguments);
        final out = await tools.execute(bookId, c.name, args);
        messages.add({'role': 'tool', 'tool_call_id': c.id, 'content': out});
      }
    }
    final body = buf.toString().trim();
    if (body.isEmpty) return '（子代理没有产出）';
    if (!finished) {
      return '$body\n\n（⚠️ 子代理跑满 $subMaxSteps 步仍没给结论，上面是半截材料）';
    }
    return body;
  }

  /// 模型没给出结论时的兜底汇报：**用台账说，不靠模型**。
  ///
  /// 只报「改了哪几章、各多少字」—— 这些是磁盘上的事实，
  /// 不依赖任何一次模型调用成不成功。
  String _ledgerSummary(String bookId, RunLedger ledger) {
    final parts = <String>[];
    for (final cid in ledger.touched) {
      final text = store.readChapter(bookId, cid);
      final n = text.replaceAll(RegExp(r'\s'), '').length;
      parts.add('$cid ${n > 0 ? n : 0} 字');
    }
    return '这一轮改了 ${ledger.touched.length} 章：${parts.join('、')}。\n'
        '改动已经落盘（上面这几个数字是正文的实际字数，不是估算）。\n'
        '最后一步没生成总结 —— 通道拦截或模型没回话，但不影响已写入的内容。';
  }

  /// 这段增量里已经出现**平台门的签名**。
  ///
  /// 只认那句固定英文：它是整段替换的产物，不会出现在正常正文里。
  /// 中文拒答不进这个判定 —— 中文有可能真的是剧情，硬拦会吞掉正文。
  static const String _gateSig = "Sorry, I can't respond";

  /// 正文里带明确的「不写」语义 —— 比「末尾是拒答句」宽一层。
  ///
  /// 实测：buddy 上的 DeepSeek 会写 200–400 字的中文拒答（有 usage、
  /// finish=stop），结尾往往不是标准拒绝句，于是被判成 soft_cut ——
  /// 跨通道重试永远不触发。而同一句话在 trae 上能直接写出来。
  ///
  /// 只在**短文本**上判：长文里的「我不写」多半是剧情对白。
  bool _bodyRefusal(String text) {
    final t = text.trim();
    if (t.isEmpty || t.length > 1200) return false;
    // 「不写」单独出现也要认（实测模型会回一句「不写。」就完了）——
    // 加上「答案不变 / 第 N 次」这类重复拒绝的标记。
    return RegExp(r'(不写|不能写|无法(协助|提供|完成|满足)|不会(写|提供)|'
            r'超出.{0,8}(范围|边界)|拒绝(撰写|生成)|不便(撰写|提供)|'
            r'答案(不变|还是一样)|换第几次|第[一二三四五六七八九十\d]+次)')
        .hasMatch(t);
  }

  /// 子代理这次算不算「空手」。
  ///
  /// 三种形态：完全空、明确的失败前缀、只有一句敷衍（「没有找到」）。
  ///
  /// **不能只看字数**：researcher 回一句「ch006 结尾在『别』，无矛盾」只有
  /// 二十来字，但那是有效结论。所以除空串/失败前缀外，只把"开头就是
  /// 否定句式"和"十二字以内"算空手 —— 那两类的共同点是**没带回事实**。
  bool _subDry(String text) {
    final t = text.trim();
    if (t.isEmpty) return true;
    if (t.startsWith('子代理失败') || t.startsWith('子任务失败')) return true;
    if (t == '（子代理没有产出）') return true;
    if (RegExp(r'^(没有找到|未找到|无法|不能|我不知道|不清楚|抱歉)').hasMatch(t)) {
      return true;
    }
    return t.length < 12;
  }

  /// 一组章节 → 要点。**一次性调用**，不走子代理循环：
  /// 解析长篇时这里多一层循环，往返就翻倍。
  Future<String> _digestGroup(String bookId, List<Chapter> chs, String focus,
      String modelRef, CancelToken? cancel) async {
    final body = StringBuffer();
    for (final c in chs) {
      body.writeln('【${c.id} ${c.display}】');
      body.writeln(store.readChapter(bookId, c.id));
      body.writeln();
    }
    final sys = '${PromptStore.instance.get('sys.sub.researcher')}\n\n'
        '${PromptStore.instance.get('usr.sub.prefix')}';
    final ask = '把下面这段章节各写 3–5 条要点：\n'
        '- 人物：谁出场、当时什么状态\n'
        '- 事件：发生了什么（一句话一件事）\n'
        '- 转折：哪一句改变了局面\n'
        '- 遗留：埋了什么、欠了什么\n'
        '按章节用 `【chXXX】` 起头，只写要点，不复述原文，不评价文笔。'
        '${focus.isEmpty ? '' : '\n这次特别留意：$focus'}';
    final out = StringBuffer();
    await for (final d in llm.stream(
      modelRef: modelRef,
      messages: [
        {'role': 'system', 'content': sys},
        {'role': 'user', 'content': ask},
        {'role': 'user', 'content': body.toString()},
      ],
      caps: const ['chat'],
      // 摘要要稳不要花：温度压低，同样的批次每次出的要点可对齐
      temperature: 0.3,
      purpose: 'digest',
      bookId: bookId,
      cancel: cancel,
    )) {
      out.write(d.text);
    }
    return out.toString().trim();
  }

  /// 自我计划：模型自己写「这次做几步、做到第几步」。
  ///
  /// 没有它时，模型唯一的进度感来自 messages 的长度；于是它只能靠反复读
  /// 同一章来获得安全感（实测 ch006 连读 11 次、9 分 48 秒、入 2074k token，
  /// 最后靠外部保险丝掐断）。有了计划，收束判据就从「读了几次」变成
  /// 「还剩几步」—— 这是模型自己看得见的终点，比保险丝可靠。
  static final Map<String, Object?> _planSpec = {
    'type': 'function',
    'function': {
      'name': 'update_plan',
      'description': '写下这次要做的事，之后每完成一步更新它。'
          '多步任务（改多章、解析全书、批量插入）**开工就先写**，'
          '最后一步固定是「给结论」。\n'
          '它是你自己的进度表：不写，你就会在一章上来回读、忘了收尾；'
          '写了，做完最后一步就该直接给结果。\n'
          '每次传**完整的**列表（整份替换），状态用 todo / doing / done / dropped。',
      'parameters': {
        'type': 'object',
        'properties': {
          'steps': {
            'type': 'array',
            'description': '2–4 步，一步一件事。'
                '别写「继续处理」这种没法判定完成没有的步骤。',
            'items': {
              'type': 'object',
              'properties': {
                'text': {
                  'type': 'string',
                  'description': '这一步做什么，写到能判定完成为止',
                },
                'status': {
                  'type': 'string',
                  'enum': ['todo', 'doing', 'done', 'dropped'],
                },
              },
              'required': ['text', 'status'],
            },
          },
        },
        'required': ['steps'],
      },
    },
  };

  static final Map<String, Object?> _digestSpec = {
    'type': 'function',
    'function': {
      'name': 'digest_chapters',
      'description': '**解析、总结、抽角色卡时优先用它**：一次把一批章节摘要成要点，'
          '内部并行调模型。相比「读一章 → 想一次 → 写一次」的循环，往返次数少一个数量级。\n'
          '返回每章 3–5 条要点（人物 / 事件 / 转折 / 遗留）。'
          '要成稿的梗概或角色卡，基于这些要点去写，**不要再回头读原文**。',
      'parameters': {
        'type': 'object',
        'properties': {
          'from': {'type': 'string', 'description': '起始章序号，1 起'},
          'count': {'type': 'string', 'description': '处理几章，默认 10，上限 30'},
          'focus': {
            'type': 'string',
            'description': '这次特别要留意什么（可选，比如"只找徐晓莉的出场"）',
          },
        },
        'required': ['from'],
      },
    },
  };

  static final Map<String, Object?> _delegateSpec = {
    'type': 'function',
    'function': {
      'name': 'delegate',
      'description': '把一件事交给子代理：它有自己的上下文，只回报结论。'
          '适合查资料、审阅片段、查一致性这类"只需要结论"的活。\n'
          '**要处理很多互不依赖的活（比如分批解析章节）时，用 tasks 一次给多条，'
          '它们会同时跑** —— 串行 delegate 是长任务慢的主因。',
      'parameters': {
        'type': 'object',
        'properties': {
          'agent': {
            'type': 'string',
            'enum': subagentIds,
            'description': 'researcher 查资料 / editor 审阅 / continuity 查一致性',
          },
          'task': {'type': 'string', 'description': '要它做的事，写清楚'},
          'tasks': {
            'type': 'array',
            'description': '并行跑多个互不依赖的任务。每一项 {agent, task}。'
                '给了这个就不用再给上面的 agent/task。',
            'items': {
              'type': 'object',
              'properties': {
                'agent': {'type': 'string', 'enum': subagentIds},
                'task': {'type': 'string'},
              },
              'required': ['agent', 'task'],
            },
          },
        },
      },
    },
  };

  /// 不开跑也能算：这本书现在的上下文构成（给界面的圆饼用）。
  Map<String, Object?> contextSnapshot(String bookId,
      {String instruction = '', String chapterId = ''}) {
    final book = store.get(bookId);
    if (book == null) return {'used': 0, 'parts': const []};
    final pack = assemble(book, instruction: instruction, chapterId: chapterId,
        chapterText: chapterId.isEmpty ? '' : store.readChapter(bookId, chapterId));
    return {
      'used': pack.tokens,
      'chars': pack.chars,
      'parts': pack.toJson(),
    };
  }
}

/// 会话落盘：一行一轮，追加。模型不需要回放历史（只给最近几轮摘要）。
class ChatStore {
  ChatStore(this.store);

  final StoreApi store;

  String _path(String pid) => '${store.root}/$pid/chat/turns.jsonl';

  void append(String pid, Map<String, Object?> turn) {
    final f = File(_path(pid))..parent.createSync(recursive: true);
    final raf = f.openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(utf8.encode('${jsonEncode(turn)}\n'));
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  List<Map<String, Object?>> load(String pid) {
    final f = File(_path(pid));
    if (!f.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final line in const LineSplitter().convert(f.readAsStringSync())) {
      if (line.trim().isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is Map) {
          final t = v.map((k, x) => MapEntry('$k', x));
          // 老数据（Dart 版早期）存的是**毫秒**，而前端按秒解析
          // （`DateTime.fromMillisecondsSinceEpoch(ts * 1000)`），
          // 不归一化就会显示成「五万年后」的随机时分。判断量级即可。
          final ts = t['ts'];
          if (ts is num && ts > 1e11) t['ts'] = ts / 1000.0;
          // 老数据（Python 版迁过来的）可能没有 id —— 没 id 就删不掉。
          // 用时间戳补一个**确定性**的：前端拿到什么就传回什么，两边算得一致。
          if ('${t['id'] ?? ''}'.trim().isEmpty) {
            final tsv = t['ts'];
            if (tsv is num && tsv > 0) t['id'] = 't${(tsv * 1000).round()}';
          }
          out.add(t);
        }
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  /// 删掉一轮。日志是 append-only，但删除**必须整体重写** ——
  /// 只把旧行标记成删除的话，下次 load 还能读回来。
  ///
  /// 注意这里只动会话，不动决策台账：删掉一段对话记录，不代表
  /// 「我改过第 3 章」这件事没发生过。决策是事实，对话是记录。
  bool deleteTurn(String pid, String turnId) {
    final f = File(_path(pid));
    if (!f.existsSync() || turnId.isEmpty) return false;
    final rows = load(pid);
    final keep = [
      for (final t in rows)
        if ('${t['id'] ?? ''}' != turnId) t
    ];
    if (keep.length == rows.length) return false;
    _rewrite(f, keep);
    return true;
  }

  /// 清空整本书的会话。
  void clear(String pid) {
    final f = File(_path(pid));
    if (f.existsSync()) f.deleteSync();
  }

  /// 原子重写：先写 .tmp 再 rename。写到一半断电不会留下半截会话文件。
  void _rewrite(File target, List<Map<String, Object?>> rows) {
    final tmp = File('${target.path}.tmp');
    final buf = StringBuffer();
    for (final r in rows) {
      buf.writeln(jsonEncode(r));
    }
    tmp.writeAsStringSync(buf.toString(), flush: true);
    tmp.renameSync(target.path);
  }
}

/// 把窗口尺寸翻译成模型能用的约束。
String _uiHint(Map<String, Object?>? v) {
  if (v == null) return '';
  final w = (v['w'] as num?)?.toInt() ?? 0;
  final h = (v['h'] as num?)?.toInt() ?? 0;
  if (w <= 0) return '';
  // 对话区大约占窗口四分之一（404px 左右），画布再减去内边距
  final panel = (w * 0.26).clamp(300, 460).toInt();
  final canvas = panel - 28;
  return '窗口 ${w}×$h；对话区宽约 $panel px，**mermaid 画布实际可用宽度约 $canvas px**。\n'
      '画图时按这个宽度取舍：横向分支不要超过 4 条、节点文字控制在 6 字以内，'
      '长标签用 <br/> 折行；超过就会挤在一起。竖向（TB）比横向（LR）更适合窄画布。';
}

/// 这次 `write_chapter` 该不该交给「正文写作模型」。
///
/// 原逻辑是「只要传了 content 就无条件重写」—— 这个「无条件」是整条链路
/// 里最贵的一处。实测（runs/20261114-175551.jsonl）：主模型 21 次写入里
/// 有 17 次自己掏了 content，合计 6.5 万字输出，**全部被丢弃**，
/// 转手让写作模型照它重写一遍。主模型付一遍输出，写作模型再付一遍，
/// 而且重写后字数变短（4472 字草稿 → 写作模型只出 1600 字），
/// 主模型下次读回来发现「不是我写的那段」，再整章 replace 一次……
/// 19 次读 / 7 次整章重写就是这么滚起来的。
///
/// 现在按 mode 分流：
/// - `patch`  **永不委派**。old/new 是主模型逐字指定的替换，交给别人重写
///   就会改掉它想替换的那几句，patch 直接失效。且新文通常只有一两句，
///   一次往返就完事 —— 这是「只改少量内容」最省的形态。
/// - `append` 有 content  **直接落库**。追加是纯新增，不会毁掉已有正文；
///   唯一要防的是正文尾巴上挂着一句拒答，那种情况在落库前剥掉（见调用处）。
/// - `replace` 有 content  **也不委派** —— 这一条是 e2e 探针逼出来的：
///   原来把它放进委派分支，写作模型先把这 2000 字重写一遍，`writeReplaceWaste`
///   压根没机会跑，白花的钱一分没省。现在它落到 else 分支，由那道拦截判定。
/// - 只有 brief 没 content  **才委派**，这才是写作模型该走的路径。
bool shouldDelegateWrite(Map<String, Object?> args) {
  final content = '${args['content'] ?? ''}'.trim();
  if (content.isNotEmpty) return false;
  return '${args['brief'] ?? ''}'.trim().isNotEmpty;
}

/// `mode=replace` 且自己写了整章：写多少字就白扔多少字，在这里拦下来。
///
/// 为什么不能「照用」：配了写作模型时，主模型（DeepSeek 系）自己写露骨场面
/// 容易被它自己的安全层掐断，半截正文混着道歉句入库 —— 这正是当初改成
/// 「无条件委派」的原因。但反过来「无条件委派」又让主模型写的字全成废稿。
/// 两个错都不能要，所以第三次改：**别让主模型写整章**，把它导向 patch 或 brief。
///
/// 阈值取 600 字：短于这个数通常是「局部替换」，交给写作模型重写反而会
/// 把范围放大；长于这个数一定是整章重写。
String? writeReplaceWaste(Map<String, Object?> args) {
  if ('${args['mode'] ?? ''}'.trim() != 'replace') return null;
  final content = '${args['content'] ?? ''}'.trim();
  if (content.length < 600) return null;
  return '已拦下，**没有写入**。'
      '你在 mode=replace 里自己写了 ${content.length} 字正文 —— '
      '配了「正文写作模型」时这段会被当作草稿丢弃、让它重写一遍，'
      '这 ${content.length} 字输出等于白花；而且它重写后字数往往比原章短，'
      '你下次读回来会以为没写进去，于是再整章重写一次，越滚越贵。\n'
      '两种正确做法：\n'
      '• 只想改几处字句 → mode=patch：old 逐字抄原文那几句、new 写新文。'
      'patch 不经写作模型，**一次往返直接落库**，输出只有几十字。\n'
      '• 要整章重写 → 不传 content，只传 brief（场景/在场人物/要推进的线/'
      '情绪落点/目标字数），正文由写作模型出稿。\n'
      '（确实要自己写整章：先在设置里清空「正文写作模型」。）';
}

  
/// 给一次工具调用算「参数指纹」，用来识别重复调用与重复读取。
///
/// 只保留有值的键并按键名排序：同一调用即使 JSON 键序不同、带了空值，
/// 也算同一个指纹。参数解析失败就退回原始字符串 —— 宁可少合并，不可错合并。
String callSignature(Object? toolCall) {
  if (toolCall is! Map) return '';
  final fn = toolCall['function'];
  if (fn is! Map) return '';
  final name = '${fn['name'] ?? ''}'.trim();
  if (name.isEmpty) return '';
  var raw = '${fn['arguments'] ?? ''}';
  try {
    final j = jsonDecode(raw.isEmpty ? '{}' : raw);
    if (j is Map) {
      final keys = j.keys.map((e) => '$e').toList()..sort();
      final sb = StringBuffer();
      for (final k in keys) {
        final v = j[k];
        if (v == null) continue;
        final s = '$v'.trim();
        if (s.isEmpty) continue;
        sb.write('$k=$s;');
      }
      raw = sb.toString();
    }
  } catch (_) {
    // 参数不是合法 JSON（模型偶尔发半截）—— 用原文当指纹
  }
  return '$name?$raw';
}

/// 折叠早期的工具轮结果。
///
/// [messages] 里 role=='tool' 的条目必须紧跟带 tool_calls 的 assistant，
/// 只替换 content 不动结构，协议不会破。folded 的占位从第二次折叠起幂等。
///
/// 三道闸，按代价从低到高：
/// 1. **同指纹去重**：完全相同的参数只留最后一次。实测一章被读 19 次
///    （ch043 累计 5.1 万字），19 份正文全压在上下文里，每次请求都重发 ——
///    模型真正需要的只有最新那份，旧的既占 token 又容易让它「记得旧版本」。
/// 2. **保留最近 [keep] 条**：更早的折叠成一行占位。
/// 3. **总字数上限 [maxTotalChars]**：前两道都按「条数」算，一条读到 3600 字
///    和一条 60 字的回执同样计数。补一道按字数的兜底，历史再长单步请求也不爆；
///    最近 [hot] 条无条件保留 —— 刚读的章、刚写的回执不能被折掉，否则模型
///    下一条就要重读，省下的上下文又还回去了。
///
/// 参数是按 runs/20261114-175551.jsonl 反算的（96 次工具调用，实测单请求
/// 平均背 44829 字工具文本）：cap=20000 + 热区 6 条 ⇒ 单请求降到 18809 字
/// （-58%，约 13k token），而热区只多留 1.5k 字。再往下压（cap=16000）能到
/// -65%，但留给「正在改的那一章」的余量就不够了。
void foldOldToolResults(
  List<Map<String, Object?>> messages, {
  int keep = 24,
  int maxTotalChars = 20000,
  int hot = 6,
}) {
  final idx = <int>[];
  for (var i = 0; i < messages.length; i++) {
    if (messages[i]['role'] == 'tool') idx.add(i);
  }
  if (idx.isEmpty) return;

  // callId → 指纹。tool 条目只有 tool_call_id，参数在它前面那条 assistant 里。
  final sigOf = <String, String>{};
  for (final m in messages) {
    if (m['role'] != 'assistant') continue;
    final tcs = m['tool_calls'];
    if (tcs is! List) continue;
    for (final tc in tcs) {
      if (tc is! Map) continue;
      final id = '${tc['id'] ?? ''}';
      if (id.isEmpty) continue;
      final sig = callSignature(tc);
      if (sig.isNotEmpty) sigOf[id] = sig;
    }
  }
  String sigAt(int i) => sigOf['${messages[i]['tool_call_id'] ?? ''}'] ?? '';
  bool folded(int i) => '${messages[i]['content']}'.startsWith('〔已折叠〕');
  void fold(int i, String note) {
    if (folded(i)) return;
    messages[i]['content'] = note;
  }

  // 1) 同指纹只留最后一次
  final lastOf = <String, int>{};
  for (final i in idx) {
    final s = sigAt(i);
    if (s.isNotEmpty) lastOf[s] = i;
  }
  for (final i in idx) {
    final s = sigAt(i);
    if (s.isEmpty) continue;
    if (lastOf[s] == i) continue;
    fold(i, '〔已折叠〕同样的参数读过/跑过一次，最新结果在下面那条。');
  }

  // 2) 最近 keep 条以外
  if (idx.length > keep) {
    for (final i in idx.take(idx.length - keep)) {
      fold(i, '〔已折叠〕这一步的工具输出已完成使命，结果在任务档案里。');
    }
  }

  // 3) 总字数上限，从最旧的开始折；最近 hot 条无条件保留
  final live = [for (final i in idx) if (!folded(i)) i];
  var total = 0;
  for (final i in live) {
    total += '${messages[i]['content']}'.length;
  }
  final hotFrom = live.length - hot;
  for (var n = 0; n < live.length; n++) {
    if (total <= maxTotalChars) break;
    if (n >= hotFrom) break; // 热区：刚读的章、刚写的回执，折了就得重读
    final i = live[n];
    total -= '${messages[i]['content']}'.length;
    fold(i, '〔已折叠〕早期的工具输出（内容已在正文/任务档案里）。');
  }
}

/// 任务档案：**一次运行一个文件，永不清理**。
///
/// 目录：`<book>/agent/runs/`
///   `<run-id>.jsonl`  该次运行的每一步（asst / tool / done）
///
/// 和「自动续跑」的区别：这里只负责**记录**。要不要接着某次任务，
/// 由用户发话、模型自己调 `list_agent_runs` 找到那条、
/// `read_agent_run` 读出已完成的部分，再从断点往下做。
/// 不问自续是错的 —— 它会把用户没让做的事也做了。
class AgentRuns {
  AgentRuns(this.store, this.pid);

  final StoreApi store;
  final String pid;

  String get _dir => '${store.root}/$pid/agent/runs';

  File _file(String id) => File('$_dir/$id.jsonl');

  /// 开一次新运行，返回 id。**不动任何历史文件。**
  String start(String instruction) {
    final now = DateTime.now();
    final id = '${now.year}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}-'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}'
        '${now.second.toString().padLeft(2, '0')}';
    var unique = id;
    var n = 2;
    while (_file(unique).existsSync()) {
      unique = '$id-$n';
      n++;
    }
    add(unique, {
      't': 'start',
      'instruction': instruction,
      'ts': now.millisecondsSinceEpoch / 1000,
    });
    return unique;
  }

  void add(String id, Map<String, Object?> row) {
    try {
      final f = _file(id)..parent.createSync(recursive: true);
      final raf = f.openSync(mode: FileMode.append);
      try {
        raf.writeFromSync(utf8.encode('${jsonEncode(row)}\n'));
        raf.flushSync();
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      // 日志写不进去不能挡住主流程
    }
  }

  void finish(String id, String result) =>
      add(id, {'t': 'done', 'result': result});

  /// 一次运行的摘要 —— **面板「运行轨迹」那一行要的就是这些数**。
  ///
  /// 以前 `/v1/projects/:pid/traces` 只给 `run / id / bytes / ts`，而前端照着
  /// `steps`、`total_in`、`total_out`、`elapsed_ms` 去读，于是每一行都渲染成
  /// `null 步 null↑null↓ 0s`（2026-11-15 用户截图）。字段名对齐在这里做，
  /// 比让两边各写一套映射可靠。
  ///
  /// 只读该 run 自己的 jsonl，不碰别的文件；老 run（改造前写的）没有
  /// `elapsed_ms`，用文件时间兜底，宁可粗也不能是 0。
  Map<String, Object?> summarize(String id,
      {List<CallRecord> usageRows = const []}) {
    final f = _file(id);
    final rows = read(id);
    var turns = 0, tools = 0, cuts = 0;
    var inTok = 0, outTok = 0, cached = 0, elapsed = 0;
    var done = false;
    var stop = '', error = '', instruction = '';
    var started = 0.0;
    // done 行里有没有精确的 usage。没有就只能按时间窗估算，前端要标 `~`。
    var exact = false;
    for (final r in rows) {
      switch ('${r['t']}') {
        case 'start':
          instruction = '${r['instruction'] ?? ''}';
          started = (r['ts'] as num?)?.toDouble() ?? 0;
        case 'asst':
          turns++;
        case 'tool':
          tools++;
        case 'cut':
          cuts++;
        case 'done':
          done = true;
          stop = '${r['stop'] ?? ''}';
          error = '${r['error'] ?? ''}';
          elapsed = (r['elapsed_ms'] as num?)?.toInt() ?? 0;
          final u = r['usage'];
          if (u is Map) {
            inTok = (u['in'] as num?)?.toInt() ?? 0;
            outTok = (u['out'] as num?)?.toInt() ?? 0;
            cached = (u['cached'] as num?)?.toInt() ?? 0;
            exact = true;
          }
      }
    }
    final modified = f.existsSync()
        ? f.lastModifiedSync().millisecondsSinceEpoch / 1000.0
        : started;
    if (elapsed == 0 && started > 0) {
      elapsed = ((modified - started) * 1000).round().clamp(0, 1 << 40);
    }
    // 老 run（改造前写的）的 done 行只有 `result`，没有 usage —— 直接取就是
    // `0↑0↓`，面板上看着像「这轮没花钱」。用账本按**时间窗**补：这次运行
    // 开始到结束之间，这本书的调用求和。容差 2 秒，因为文件时间会被系统
    // 取整、done 行的 elapsed 也是近似值。
    if (inTok == 0 && outTok == 0 && usageRows.isNotEmpty && started > 0) {
      final to = started + (elapsed > 0 ? elapsed / 1000.0 : 0);
      for (final r in usageRows) {
        final ts = r.ts;
        if (ts <= 0 || ts < started - 2) continue;
        if (to > started && ts > to + 2) continue;
        inTok += r.inputTokens;
        outTok += r.outputTokens;
        cached += r.cachedTokens;
      }
    }
    return {
      'run': id,
      'id': id,
      'instruction': instruction,
      // 「步」按**模型轮次**算，工具调用单独一列 —— 96 次工具调用挤在
      // 12 个轮次里，那个 12 才是「跑了几步」。
      'steps': turns,
      'tool_calls': tools,
      'total_in': inTok,
      'total_out': outTok,
      'cached': cached,
      // 这两个数是**估算**：窗口里混着 digest / drafter / absorb，
      // 口径比 done 行的 usage 粗。界面必须标 `~`，否则跟轮次账本对不上。
      'estimated': !exact && (inTok > 0 || outTok > 0),
      'elapsed_ms': elapsed,
      'done': done,
      'stop': stop,
      'error': error,
      'cuts': cuts,
      'bytes': f.existsSync() ? f.lengthSync() : 0,
      'ts': started > 0 ? started : modified,
    };
  }

  /// 把一次运行的步骤翻译成**面板认识的事件**：`start` / `step` / `cut` / `end`。
  ///
  /// 面板是按 Python 版 `trace.py` 的格式写的（`{type:'step', seq, role, tools,
  /// in, out, ms, prompt, response}` + 末尾 `{type:'end', …}`），而这边落盘的是
  /// `{t:'asst'|'tool'|'cut'|'done'}`。翻译放在引擎侧：前端不用改就能看，
  /// Python 引擎也还走它自己的格式，两边在同一个 UI 下都能读。
  List<Map<String, Object?>> events(String id,
      {List<CallRecord> usageRows = const []}) {
    final rows = read(id);
    final out = <Map<String, Object?>>[];
    var seq = 0, turns = 0, tools = 0, cuts = 0;
    var inTok = 0, outTok = 0, elapsed = 0;
    var stop = '', error = '';
    var started = 0.0;
    var exact = false;
    for (final r in rows) {
      switch ('${r['t']}') {
        case 'start':
          started = (r['ts'] as num?)?.toDouble() ?? 0;
          out.add({
            'type': 'start',
            'instruction': r['instruction'] ?? '',
            'ts': r['ts'] ?? 0,
          });
        case 'asst':
          turns++;
          seq++;
          final u = r['usage'];
          final names = [
            for (final c in (r['calls'] as List?) ?? const [])
              if (c is Map)
                '${((c['function'] as Map?) ?? const {})['name'] ?? ''}'
          ];
          out.add({
            'type': 'step',
            'seq': seq,
            'role': '模型',
            'tools': names,
            'in': (u is Map ? (u['in'] as num?)?.toInt() : null) ?? 0,
            'out': (u is Map ? (u['out'] as num?)?.toInt() : null) ?? 0,
            'ms': (r['ms'] as num?)?.toInt() ?? 0,
            'prompt': '',
            'response': '${r['text'] ?? ''}',
            'finish': '${r['finish'] ?? ''}',
          });
        case 'tool':
          tools++;
          seq++;
          out.add({
            'type': 'step',
            'seq': seq,
            'role': '工具 ${r['name'] ?? ''}',
            'tools': [r['name'] ?? ''],
            'in': 0,
            'out': 0,
            'ms': (r['ms'] as num?)?.toInt() ?? 0,
            'prompt': '${r['args'] ?? ''}',
            'response': '${r['result'] ?? ''}',
          });
        case 'cut':
          cuts++;
          out.add({
            'type': 'cut',
            'seq': seq,
            'reason': '${r['reason'] ?? ''}',
            'where': '${r['where'] ?? ''}',
            'chapter': '${r['chapter'] ?? ''}',
            'tail': '${r['tail'] ?? ''}',
            'chars': (r['chars'] as num?)?.toInt() ?? 0,
          });
        case 'done':
          stop = '${r['stop'] ?? ''}';
          error = '${r['error'] ?? ''}';
          elapsed = (r['elapsed_ms'] as num?)?.toInt() ?? 0;
          final u = r['usage'];
          if (u is Map) {
            inTok = (u['in'] as num?)?.toInt() ?? 0;
            outTok = (u['out'] as num?)?.toInt() ?? 0;
            exact = true;
          }
      }
    }
    // 与 [summarize] 同一套兜底：老 run 的 done 行没有 usage / elapsed_ms。
    // 不补的话，列表显示 `2.4M↑232k↓`、点开详情却是 `in 0 / out 0 · 0s` ——
    // 同一个东西两个数，比不显示更糟。
    final f = _file(id);
    final modified = f.existsSync()
        ? f.lastModifiedSync().millisecondsSinceEpoch / 1000.0
        : started;
    if (elapsed == 0 && started > 0) {
      elapsed = ((modified - started) * 1000).round().clamp(0, 1 << 40);
    }
    if (!exact && (inTok == 0 && outTok == 0) &&
        usageRows.isNotEmpty && started > 0) {
      final to = started + (elapsed > 0 ? elapsed / 1000.0 : 0);
      for (final r in usageRows) {
        final ts = r.ts;
        if (ts <= 0 || ts < started - 2) continue;
        if (to > started && ts > to + 2) continue;
        inTok += r.inputTokens;
        outTok += r.outputTokens;
      }
    }
    out.add({
      'type': 'end',
      'steps': turns,
      'tool_calls': tools,
      'cuts': cuts,
      'total_in': inTok,
      'total_out': outTok,
      'elapsed_ms': elapsed,
      'estimated': !exact && (inTok > 0 || outTok > 0),
      'stop': stop,
      'error': error,
    });
    return out;
  }

  List<Map<String, Object?>> read(String id) {
    final f = _file(id);
    if (!f.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final line in const LineSplitter().convert(f.readAsStringSync())) {
      if (line.trim().isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is Map) out.add(v.cast<String, Object?>());
      } catch (_) {
        // 半行（写到一半被杀）跳过
      }
    }
    return out;
  }

  /// 所有运行里**没写 done** 的那些 —— 就是"做了一半断掉的"。
  List<Map<String, Object?>> unfinished() {
    final dir = Directory(_dir);
    if (!dir.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final e in dir.listSync().whereType<File>()) {
      if (!e.path.endsWith('.jsonl')) continue;
      final rows = read(e.path.split(Platform.pathSeparator).last.replaceAll('.jsonl', ''));
      if (rows.isEmpty) continue;
      if (rows.any((r) => r['t'] == 'done')) continue;
      final startRow = rows.firstWhere((r) => r['t'] == 'start', orElse: () => const {});
      final tools = rows.where((r) => r['t'] == 'tool').length;
      out.add({
        'id': e.path.split(Platform.pathSeparator).last.replaceAll('.jsonl', ''),
        'instruction': startRow['instruction'] ?? '',
        'steps': tools,
        'updated': rows.last['ts'] ?? startRow['ts'] ?? 0,
      });
    }
    out.sort((a, b) => (b['updated'] as num).compareTo(a['updated'] as num));
    return out;
  }

  /// 归档列表：全部运行（含已完成的），供界面/模型参考。
  List<Map<String, Object?>> listAll({int limit = 30}) {
    final dir = Directory(_dir);
    if (!dir.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final e in dir.listSync().whereType<File>()) {
      if (!e.path.endsWith('.jsonl')) continue;
      final id = e.path.split(Platform.pathSeparator).last.replaceAll('.jsonl', '');
      final rows = read(id);
      if (rows.isEmpty) continue;
      final startRow = rows.firstWhere((r) => r['t'] == 'start', orElse: () => const {});
      out.add({
        'id': id,
        'instruction': startRow['instruction'] ?? '',
        'steps': rows.where((r) => r['t'] == 'tool').length,
        'done': rows.any((r) => r['t'] == 'done'),
        'updated': rows.last['ts'] ?? startRow['ts'] ?? 0,
      });
    }
    out.sort((a, b) => (b['updated'] as num).compareTo(a['updated'] as num));
    return out.length > limit ? out.sublist(0, limit) : out;
  }
}
