/// 剧情程式的推导引擎：**一步一步想，每一步都过闸**。
///
/// 为什么不让模型一次吐出整本书的剧情 —— 实测过，一次生成的节拍是
/// 「主角去拍卖会买下丹药」这种**孤立事件**：每一条都成立，合起来没有落差。
/// 因为"排大纲"这个任务里，模型同时在干五件互相打架的事：定卖点、排对手、
/// 控节奏、想桥段、摊到章。挤在一次解码里，它只会给最省事的那一版。
///
/// 所以拆成五步，每步只干一件事，上一步的**结构化结论**喂给下一步：
///
///   1. 卖点      —— 这本书兑现哪一类欲望，主角凭什么（资格感），代价是什么
///   2. 压力阶梯  —— 对手从低到高站成一座塔，每层的"看不上"必须合理
///   3. 张力曲线  —— 8-12 个节点，标压/爽分值，必须有多谷多峰
///   4. 程式单元  —— 每个节点做成七环（落差/误判/引爆/兑现/代价/见证/收益/钩子）
///   5. 摊章      —— 单元摊到章，每章至少 3 环
///
/// 每一步都过 `plot_check.dart` 的闸门，不过就用**具体问题清单**打回重排一次。
/// 闸门不通过时会重试，但只重试一次 —— 第二次还不过就照实落盘并报诊断，
/// 不假装通过（"没查"和"查过没问题"混起来是最典型的自欺）。
library;

import 'dart:convert';

import 'llm.dart';
import 'models.dart';
import 'plot_check.dart';
import 'plot_model.dart';
import 'prompt_store.dart';
import 'runtime.dart' show CancelToken;

class PlotBuild {
  PlotBuild({
    this.program,
    PlotReport? report,
    this.trace = const [],
    this.error = '',
  }) : report = report ?? PlotReport(const []);

  final PlotProgram? program;
  final PlotReport report;

  /// 每一步花了什么、闸门说了什么。**要能看见**，否则用户无法判断
  /// 这份程式是"推导出来的"还是"编出来的"。
  final List<String> trace;
  final String error;

  bool get ok => program != null && report.ok;

  String get summary {
    if (error.isNotEmpty) return '剧情程式没做成：$error';
    final p = program;
    if (p == null) return '剧情程式没做成';
    return '${p.digest}\n${report.digest}';
  }
}

class PlotEngine {
  PlotEngine({
    required this.llm,
    required this.root,
    this.prompts,
  });

  final LlmClient llm;

  /// 小说库根目录（`PlotStore` 用它拼 `<root>/<pid>/plot/program.json`）。
  final String root;
  final PromptStore? prompts;

  PromptStore get _p => prompts ?? PromptStore.instance;

  /// 本次推导用的模型。**必须传到每一次调用上** —— 否则用户配的写作模型
  /// 在排程式这一层会被忽略，悄悄回落到默认厂商。
  String _modelRef = '';

  /// 最近一次调用失败的原因。**要报出去** —— 否则「没拿到 JSON」会把
  /// 「没密钥」「模型不存在」和「模型答歪了」混成同一句话，排查时全靠猜。
  String _lastError = '';

  /// 跑完整条推导链。`chapters` 是本卷要排的章数。
  Future<PlotBuild> build({
    required Project book,
    int chapters = 10,
    String modelRef = '',
    CancelToken? cancel,
    void Function(String step, String note)? onStep,
  }) async {
    final store = PlotStore(root);
    _modelRef = modelRef;
    final trace = <String>[];
    void note(String s) {
      trace.add(s);
      onStep?.call('plot', s);
    }

    final cast = [
      for (final c in book.characters) '${c.name}（${c.role.isEmpty ? '角色' : c.role}）'
    ];
    final names = [for (final c in book.characters) c.name];
    final protagonist = _protagonist(book);

    // ---- 1. 卖点 ----
    final sell = await _step(
      slot: 'usr.plot.sell',
      vars: {
        'genre': book.genre.isEmpty ? '（未指定）' : book.genre,
        'premise': _clip(book.premise, 600),
        'cast': cast.isEmpty ? '（还没有人物）' : cast.join('、'),
        'catalog': _catalog(book),
      },
      purpose: 'plot.sell',
      bookId: book.id,
      cancel: cancel,
      maxTokens: 6000,
      check: (j) {
        final out = <PlotIssue>[];
        if ('${j['promise'] ?? ''}'.trim().length < 10) {
          out.add(PlotIssue('P1', '卖点', 'promise 没写出来（要写清谁在谁面前变成什么）'));
        }
        if ('${j['deficit'] ?? ''}'.trim().isEmpty) {
          out.add(PlotIssue('P2', '卖点', 'deficit 空 —— 没有代价的强，赢几次都一样便宜'));
        }
        return PlotReport(out);
      },
    );
    if (sell == null) {
      return PlotBuild(error: '第一步（卖点）没有拿到 JSON${_why()}', trace: trace);
    }
    final promise = PlotPromise.fromJson(sell);
    note('① 卖点：${promise.promise}');

    // ---- 2. 压力阶梯 ----
    final ladder = await _step(
      slot: 'usr.plot.ladder',
      vars: {
        'promise': promise.promise,
        'standing': promise.standing,
        'deficit': promise.deficit,
        'cast': cast.isEmpty ? '（还没有人物，全部写「待命名·身份」）' : cast.join('、'),
      },
      purpose: 'plot.ladder',
      bookId: book.id,
      cancel: cancel,
      maxTokens: 12000,
      check: (j) {
        final rows = _list(j['rungs']);
        final out = <PlotIssue>[];
        if (rows.length < 4) {
          out.add(PlotIssue('L1', '阶梯', '只有 ${rows.length} 层，塔太矮，撑不住一本长篇'));
        }
        for (var i = 0; i < rows.length; i++) {
          final r = Rung.fromJson(rows[i]);
          final at = '第${r.level == 0 ? i + 1 : r.level}层';
          if (r.who.isEmpty) out.add(PlotIssue('L2', at, 'who 空'));
          if (r.whyScorn.isEmpty) {
            out.add(PlotIssue('L3', at, 'why_scorn 空 —— 他不看不上主角，这场冲突就不成立'));
          }
          if (r.beatenBy.isEmpty) out.add(PlotIssue('L4', at, 'beaten_by 空'));
          if (r.exits.isEmpty) {
            out.add(PlotIssue('L5', at, 'exits 空 —— 他倒台后位置真空，世界就假了'));
          }
        }
        return PlotReport(out);
      },
    );
    if (ladder == null) {
      return PlotBuild(error: '第二步（压力阶梯）没有拿到 JSON${_why()}', trace: trace);
    }
    final rungs = [for (final r in _list(ladder['rungs'])) Rung.fromJson(r)];
    note('② 阶梯 ${rungs.length} 层：${rungs.map((r) => r.who).join(' → ')}');

    // ---- 3. 张力曲线 ----
    final curveRaw = await _step(
      slot: 'usr.plot.curve',
      vars: {
        'promise': promise.promise,
        'rungs': rungs.map((r) => r.line).join('\n'),
        'chapters': '$chapters',
      },
      purpose: 'plot.curve',
      bookId: book.id,
      cancel: cancel,
      maxTokens: 12000,
      check: (j) => checkCurve([for (final c in _list(j['beats'])) CurvePoint.fromJson(c)]),
    );
    if (curveRaw == null) {
      return PlotBuild(error: '第三步（张力曲线）没有拿到 JSON${_why()}', trace: trace);
    }
    final curve = [for (final c in _list(curveRaw['beats'])) CurvePoint.fromJson(c)];
    note('③ 曲线 ${curve.length} 点 · ${_curveShape(curve)}');

    // ---- 4. 程式单元：按曲线分批，后一批要看前一批（去重靠它）----
    final units = <PlotUnit>[];
    for (var from = 0; from < curve.length; from += 3) {
      final end = (from + 3) > curve.length ? curve.length : from + 3;
      final pts = curve.sublist(from, end);
      final prevLine = units.isEmpty
          ? '（这是第一个单元）'
          : '${units.last.id} type=${units.last.type} '
              '兑现=${_clip(units.last.payoff, 40)}';
      final raw = await _step(
        slot: 'usr.plot.unit',
        vars: {
          'promise': promise.promise,
          'taboo': promise.taboo.isEmpty ? '（未指定）' : promise.taboo.join(' / '),
          'rungs': rungs.map((r) => r.line).join('\n'),
          'points': pts.map((c) => c.line).join('\n'),
          'prev': prevLine,
          'cast': cast.isEmpty ? '（还没有人物）' : cast.join('、'),
        },
        purpose: 'plot.unit',
        bookId: book.id,
        cancel: cancel,
        maxTokens: 16000,
        check: (j) {
          final rows = _list(j['units']);
          if (rows.isEmpty) {
            return PlotReport([PlotIssue('U0', '单元', '这一批一个单元都没给')]);
          }
          // 只查这一批 + 前一个（相邻同 type 那条要看边界）
          final probe = [
            if (units.isNotEmpty) units.last,
            for (final r in rows) PlotUnit.fromJson(r),
          ];
          final rep = checkUnits(probe, cast: names, protagonist: protagonist);
          return PlotReport([
            for (final i in rep.issues)
              if (i.code != 'U11') i // 批次边界会误报层级倒挂
          ]);
        },
      );
      if (raw == null) {
        note('④ 第 ${from + 1}-$end 点：没拿到 JSON，跳过这一批');
        continue;
      }
      final got = [for (final r in _list(raw['units'])) PlotUnit.fromJson(r)];
      units.addAll(got);
      note('④ 单元 +${got.length}：${got.map((u) => plotTypeCn[u.type] ?? u.type).join('、')}');
    }
    if (units.isEmpty) return PlotBuild(error: '第四步一个单元都没成', trace: trace);

    // ---- 5. 摊章 ----
    final titles = _titles(book, chapters);
    final chaptersRaw = await _step(
      slot: 'usr.plot.chapters',
      vars: {
        'units': units.map((u) => _unitLine(u)).join('\n\n'),
        'titles': titles,
      },
      purpose: 'plot.chapters',
      bookId: book.id,
      cancel: cancel,
      maxTokens: 20000,
      check: (j) {
        final rows = [
          for (final c in _list(j['chapters'])) PlanChapter.fromJson(c)
        ];
        return checkChapters(rows, chaptersTotal: chapters, units: units);
      },
    );
    if (chaptersRaw == null) {
      return PlotBuild(error: '第五步（摊章）没有拿到 JSON${_why()}', trace: trace);
    }
    final plan = [for (final c in _list(chaptersRaw['chapters'])) PlanChapter.fromJson(c)];
    note('⑤ 摊章 ${plan.length} 章');

    final program = PlotProgram(
      chaptersTotal: chapters,
      model: modelRef.isEmpty ? 'default' : modelRef,
      at: DateTime.now().millisecondsSinceEpoch,
      promise: promise,
      rungs: rungs,
      curve: curve,
      units: units,
      chapters: plan,
    );
    final report = checkProgram(program, cast: names, protagonist: protagonist);
    store.save(book.id, program);
    note('闸门：${report.ok ? '通过' : '${report.blocking.length} 条未解决（已如实落盘）'}');
    return PlotBuild(program: program, report: report, trace: trace);
  }

  // ------------------------------------------------------------ 内部

  /// 跑一步：解析 JSON → 过闸 → 不过就把问题清单回灌重来一次。
  Future<Map<String, Object?>?> _step({
    required String slot,
    required Map<String, String> vars,
    required String purpose,
    required String bookId,
    required int maxTokens,
    required PlotReport Function(Map<String, Object?>) check,
    CancelToken? cancel,
  }) async {
    final sys = _p.get('sys.plot');
    var user = _p.fill(slot, vars);
    Map<String, Object?>? last;
    for (var attempt = 0; attempt < 2; attempt++) {
      final raw = await _ask(sys, user, purpose, bookId, maxTokens, cancel);
      final obj = _objOf(raw);
      if (obj == null) {
        // 留证据：是空返回（上游拒答/超时）、被截断，还是答歪了。
        final head = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
        _lastError = raw.trim().isEmpty
            ? '模型返回空（可能超时或被拒）'
            : '返回值不是合法 JSON（${raw.length} 字）：'
                '${head.length > 120 ? head.substring(0, 120) : head}';
        user = '$user\n\n上一版不是合法 JSON（可能被截断，也可能带了说明文字）。'
            '只输出那个 JSON 对象本身，第一个字符必须是 {，不要代码块。';
        continue;
      }
      last = obj;
      final rep = check(obj);
      if (rep.ok) return obj;
      user = '$user\n\n${rep.paddle}';
    }
    // 两版都不合格：**带回最后一版**，让上层照实落盘并报诊断，不假装通过
    return last;
  }

  Future<String> _ask(String sys, String user, String purpose, String bookId,
      int maxTokens, CancelToken? cancel) async {
    try {
      final (reply, _, _) = await llm.call(
        modelRef: _modelRef,
        messages: [
          {'role': 'system', 'content': sys},
          {'role': 'user', 'content': user},
        ],
        caps: const ['chat'],
        temperature: 0.75,
        maxTokens: maxTokens,
        purpose: purpose,
        bookId: bookId,
        cancel: cancel,
      );
      if (reply.content.trim().isEmpty) {
        // **空返回有四种原因，不能混成一句"没拿到 JSON"**：
        // 预算被思考吃光（finish=length）、内容过滤、上游拒答、连接断了。
        _lastError = '返回空正文（finish=${reply.finish.isEmpty ? '?' : reply.finish}，'
            '思考 ${reply.reasoning.length} 字）';
      }
      return reply.content;
    } catch (e) {
      _lastError = '$e';
      return '';
    }
  }

  /// 从返回值里抠出最外层 JSON 对象。模型爱套 ```json 围栏，也爱在前面加一句"好的"。
  static Map<String, Object?>? _objOf(String raw) {
    var t = raw.trim();
    if (t.isEmpty) return null;
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(t);
    if (fence != null) t = fence.group(1)!.trim();
    final a = t.indexOf('{');
    final b = t.lastIndexOf('}');
    if (a < 0 || b <= a) return null;
    try {
      final v = jsonDecode(t.substring(a, b + 1));
      if (v is! Map) return null;
      return v.map((k, x) => MapEntry('$k', x));
    } catch (_) {
      return null;
    }
  }

  static List<Map<String, Object?>> _list(Object? v) => [
        if (v is List)
          for (final e in v)
            if (e is Map) e.map((k, x) => MapEntry('$k', x))
      ];

  String _why() => _lastError.isEmpty ? '' : '（原因：$_lastError）';

  static String _clip(String s, int n) =>
      s.length <= n ? s : '${s.substring(0, n)}…';

  static String _protagonist(Project book) {
    for (final c in book.characters) {
      if (c.role.contains('主角') || c.role.toLowerCase() == 'protagonist') {
        return c.name;
      }
    }
    return '';
  }

  static String _catalog(Project book) {
    final chs = book.ordered();
    if (chs.isEmpty) return '（还没有章节，这是一本新书）';
    final head = chs.length <= 12 ? chs : chs.take(12).toList();
    return head
        .map((c) =>
            '${c.display}：${c.summary.isEmpty ? '（无摘要）' : _clip(c.summary, 40)}')
        .join('\n');
  }

  static String _titles(Project book, int chapters) {
    final ordered = book.ordered();
    // 用**位置**不用 `order` 字段：老书里 order 有断号（删过章），
    // 按字段算会把「第 7 章」的标题安到第 9 章上。
    final have = {
      for (var i = 0; i < ordered.length; i++) i + 1: ordered[i].display
    };
    return [
      for (var i = 1; i <= chapters; i++)
        '第$i章${have.containsKey(i) ? '：${have[i]}' : '：（待定）'}'
    ].join('\n');
  }

  static String _unitLine(PlotUnit u) => [
        '${u.id}（${u.at} · ${plotTypeCn[u.type] ?? u.type} · ${u.stage} · 第${u.rung}层 · '
            '占 ${u.chapters} 章）',
        '落差：${u.setup}',
        '误判：${u.misread}',
        '引爆：${u.trigger}',
        '兑现：${u.payoff}',
        '代价：${u.cost}',
        '见证：${u.witness}',
        '收益：${u.gain}',
        '钩子：${u.hook}',
      ].join('\n');

  /// 曲线的一行摘要：压 → 爽的走势，肉眼看出有没有起伏。
  static String _curveShape(List<CurvePoint> pts) => pts
      .map((p) => p.relief >= 8 ? '▲' : (p.pressure >= 8 ? '▼' : '·'))
      .join();
}
