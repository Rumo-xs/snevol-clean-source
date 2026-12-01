/// 剧情程式的数据协议：**把一个"爽点"拆成可以校验的因果链**。
///
/// 为什么不是直接把 beat 写得更热闹 —— 见 `docs/PLOT_ENGINE.md`：
/// 「主角去拍卖会买下丹药」这句话的问题不在文采，在于它没有落差关系。
/// 爽点是「谁以为他是谁 → 他实际是谁 → 当着谁的面被推翻」这一整套关系，
/// 拆开就是七环（落差/误判/引爆/兑现/代价/见证/收益/升级）。
///
/// 落盘位置：`<项目根>/<pid>/plot/program.json`。
/// 不塞进 `project.json` 的理由：它是**推导产物**，可以整份重算，
/// 塞进正模型会让每次保存都带上一坨几百行的中间结果。
library;

import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'paths.dart';
import 'textio.dart';

/// 十二种程式类型。相邻单元不许同 type —— 连用三次，读者会把套路认出来。
const List<String> plotTypes = [
  'misread_slap',
  'identity_reveal',
  'rescue_bigshot',
  'trial_win',
  'underdog_bet',
  'expert_shame',
  'debt_return',
  'sacrifice_trade',
  'hidden_card',
  'buy_over',
  'rule_reversal',
  'humiliation_reversal',
];

const Map<String, String> plotTypeCn = {
  'misread_slap': '误判当众打脸',
  'identity_reveal': '身份掀牌',
  'rescue_bigshot': '救下更高层人物',
  'trial_win': '公开考核取胜',
  'underdog_bet': '以弱赌强赢在规则',
  'expert_shame': '用对手的专业羞辱对手',
  'debt_return': '旧恩旧债回流',
  'sacrifice_trade': '舍此换彼',
  'hidden_card': '底牌只露一角',
  'buy_over': '收编对手的人',
  'rule_reversal': '用规矩反杀立规矩的人',
  'humiliation_reversal': '受辱现场原地反转',
};

const List<String> plotStages = ['家族', '宗门', '商界', '朝堂', '擂台', '秘境', '市井'];

/// 七环的小写值 → 中文。写作时 beat 前面挂这个中文标签，
/// 写手看到「〔兑现·4〕」就知道这一段是全章的重量所在，不会写成过场。
const Map<String, String> plotRingCn = {
  'setup': '落差',
  'misread': '误判',
  'trigger': '引爆',
  'payoff': '兑现',
  'cost': '代价',
  'witness': '见证',
  'gain': '收益',
  'hook': '钩子',
};

const List<String> plotRings = [
  'setup', 'misread', 'trigger', 'payoff', 'cost', 'witness', 'gain', 'hook'
];

String _s(Object? v) => v == null ? '' : '$v'.trim();
int _i(Object? v, [int d = 0]) =>
    v is num ? v.toInt() : int.tryParse('$v'.trim()) ?? d;
List<String> _ls(Object? v) =>
    v is List ? [for (final e in v) _s(e)].where((e) => e.isNotEmpty).toList() : const [];
Map<String, Object?> _m(Object? v) =>
    v is Map ? v.map((k, x) => MapEntry('$k', x)) : const {};

/// 卖点：这本书兑现的是哪一种欲望，以及主角凭什么。**deficit 空 = 爽感贬值**。
class PlotPromise {
  PlotPromise({
    this.promise = '',
    this.standing = '',
    this.deficit = '',
    List<String>? flavors,
    List<String>? taboo,
  })  : flavors = flavors ?? <String>[],
        taboo = taboo ?? <String>[];

  final String promise;
  final String standing;
  final String deficit;
  final List<String> flavors;
  final List<String> taboo;

  factory PlotPromise.fromJson(Map<String, Object?> j) => PlotPromise(
        promise: _s(j['promise']),
        standing: _s(j['standing']),
        deficit: _s(j['deficit']),
        flavors: _ls(j['flavors']),
        taboo: _ls(j['taboo']),
      );

  Map<String, Object?> toJson() => {
        'promise': promise,
        'standing': standing,
        'deficit': deficit,
        'flavors': flavors,
        'taboo': taboo,
      };

  String get line => [
        if (promise.isNotEmpty) '卖点：$promise',
        if (standing.isNotEmpty) '资格感：$standing',
        if (deficit.isNotEmpty) '代价：$deficit',
        if (taboo.isNotEmpty) '绝不做：${taboo.join(' / ')}',
      ].join('\n');
}

/// 压力阶梯的一层。`holds` 是他压住主角的资源，`whyScorn` 是误判的依据。
class Rung {
  Rung({
    this.level = 0,
    this.who = '',
    this.holds = '',
    this.whyScorn = '',
    this.beatenBy = '',
    this.cost = '',
    this.leadsTo = 0,
    this.exits = '',
  });

  final int level;
  final String who;
  final String holds;
  final String whyScorn;
  final String beatenBy;
  final String cost;
  final int leadsTo;
  final String exits;

  factory Rung.fromJson(Map<String, Object?> j) => Rung(
        level: _i(j['level']),
        who: _s(j['who']),
        holds: _s(j['holds']),
        whyScorn: _s(j['why_scorn']),
        beatenBy: _s(j['beaten_by']),
        cost: _s(j['cost']),
        leadsTo: _i(j['leads_to']),
        exits: _s(j['exits']),
      );

  Map<String, Object?> toJson() => {
        'level': level,
        'who': who,
        'holds': holds,
        'why_scorn': whyScorn,
        'beaten_by': beatenBy,
        'cost': cost,
        'leads_to': leadsTo,
        'exits': exits,
      };

  String get line => '$level. $who（握着$holds）· 看不上：$whyScorn · 败于$beatenBy';
}

/// 张力曲线的一个节点。`pressure` 是读者被压的难受度，`relief` 是爽到的高度。
class CurvePoint {
  CurvePoint({
    this.at = '',
    this.label = '',
    this.pressure = 0,
    this.relief = 0,
    this.stage = '',
    this.rung = 0,
    this.shape = '',
  });

  final String at;
  final String label;
  final int pressure;
  final int relief;
  final String stage;
  final int rung;
  final String shape;

  factory CurvePoint.fromJson(Map<String, Object?> j) => CurvePoint(
        at: _s(j['at']),
        label: _s(j['label']),
        pressure: _i(j['pressure']).clamp(0, 10),
        relief: _i(j['relief']).clamp(0, 10),
        stage: _s(j['stage']),
        rung: _i(j['rung']),
        shape: _s(j['shape']),
      );

  Map<String, Object?> toJson() => {
        'at': at,
        'label': label,
        'pressure': pressure,
        'relief': relief,
        'stage': stage,
        'rung': rung,
        'shape': shape,
      };

  /// 章号（`第7章` / `ch007` / `7` 都能认）。认不出返回 0。
  int get chapterNo =>
      int.tryParse(RegExp(r'\d+').firstMatch(at)?.group(0) ?? '') ?? 0;

  String get line => '$at（压$pressure/爽$relief·$stage）$label';
}

/// 一个程式单元 = 七环咬合。**这是整层的核心结构**。
class PlotUnit {
  PlotUnit({
    this.id = '',
    this.at = '',
    this.type = '',
    this.stage = '',
    this.rung = 0,
    this.setup = '',
    this.misread = '',
    this.trigger = '',
    this.payoff = '',
    this.cost = '',
    this.witness = '',
    this.gain = '',
    this.hook = '',
    this.chapters = 1,
  });

  final String id;
  final String at;
  final String type;
  final String stage;
  final int rung;
  final String setup;
  final String misread;
  final String trigger;
  final String payoff;
  final String cost;
  final String witness;
  final String gain;
  final String hook;
  final int chapters;

  factory PlotUnit.fromJson(Map<String, Object?> j) => PlotUnit(
        id: _s(j['id']),
        at: _s(j['at']),
        type: _s(j['type']),
        stage: _s(j['stage']),
        rung: _i(j['rung']),
        setup: _s(j['setup']),
        misread: _s(j['misread']),
        trigger: _s(j['trigger']),
        payoff: _s(j['payoff']),
        cost: _s(j['cost']),
        witness: _s(j['witness']),
        gain: _s(j['gain']),
        hook: _s(j['hook']),
        chapters: _i(j['chapters'], 1).clamp(1, 6).toInt(),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'at': at,
        'type': type,
        'stage': stage,
        'rung': rung,
        'setup': setup,
        'misread': misread,
        'trigger': trigger,
        'payoff': payoff,
        'cost': cost,
        'witness': witness,
        'gain': gain,
        'hook': hook,
        'chapters': chapters,
      };

  int get chapterNo =>
      int.tryParse(RegExp(r'\d+').firstMatch(at)?.group(0) ?? '') ?? 0;

  /// 七环里哪几环是空的。空环 = 这一段落空，不是"节奏快"。
  List<String> get missingRings => [
        if (setup.isEmpty) 'setup',
        if (misread.isEmpty) 'misread',
        if (trigger.isEmpty) 'trigger',
        if (payoff.isEmpty) 'payoff',
        if (cost.isEmpty) 'cost',
        if (witness.isEmpty) 'witness',
        if (gain.isEmpty) 'gain',
        if (hook.isEmpty) 'hook',
      ];

  /// 见证人名字（`名字：台词` 里冒号前那一段；全角半角都认）。
  String get witnessName {
    final m = RegExp(r'^([^：:]{1,8})[：:]').firstMatch(witness.trim());
    return m == null ? '' : m.group(1)!.trim();
  }
}

/// 摊到章的一条 beat，带环标签与强度。
class PlanBeat {
  PlanBeat({this.ring = '', this.text = '', this.intensity = 3});

  final String ring;
  final String text;
  final int intensity;

  factory PlanBeat.fromJson(Map<String, Object?> j) => PlanBeat(
        ring: _s(j['ring']).toLowerCase(),
        text: _s(j['text']),
        intensity: _i(j['intensity'], 3).clamp(1, 5).toInt(),
      );

  Map<String, Object?> toJson() =>
      {'ring': ring, 'text': text, 'intensity': intensity};

  /// 写进 `Chapter.beats` 的形态：`〔兑现·4〕他把族长印按在婚书上`。
  /// 前缀不是装饰 —— 写手靠它判断这一段的分量，不会把高潮写成过场。
  String get tagged => '〔${plotRingCn[ring] ?? ring}·$intensity〕$text';
}

class PlanChapter {
  PlanChapter({
    this.n = 0,
    this.title = '',
    this.purpose = '',
    this.hold = false,
    List<PlanBeat>? beats,
  }) : beats = beats ?? <PlanBeat>[];

  final int n;
  final String title;
  final String purpose;

  /// 「憋章」：只压不爽。允许存在，但配额有限 —— 全是憋章等于没剧情。
  final bool hold;
  final List<PlanBeat> beats;

  factory PlanChapter.fromJson(Map<String, Object?> j) => PlanChapter(
        n: _i(j['n']),
        title: _s(j['title']),
        purpose: _s(j['purpose']),
        hold: j['hold'] == true,
        beats: [
          for (final b in (j['beats'] as List?) ?? const [])
            PlanBeat.fromJson(_m(b)),
        ],
      );

  Map<String, Object?> toJson() => {
        'n': n,
        'title': title,
        'purpose': purpose,
        'hold': hold,
        'beats': [for (final b in beats) b.toJson()],
      };

  Set<String> get rings => {for (final b in beats) b.ring};
}

/// 整份剧情程式。可以整份重算 —— 它不进 `project.json`。
class PlotProgram {
  PlotProgram({
    this.version = 1,
    this.chaptersTotal = 0,
    this.model = '',
    this.at = 0,
    PlotPromise? promise,
    List<Rung>? rungs,
    List<CurvePoint>? curve,
    List<PlotUnit>? units,
    List<PlanChapter>? chapters,
  })  : promise = promise ?? PlotPromise(),
        rungs = rungs ?? <Rung>[],
        curve = curve ?? <CurvePoint>[],
        units = units ?? <PlotUnit>[],
        chapters = chapters ?? <PlanChapter>[];

  final int version;
  final int chaptersTotal;
  final String model;
  final int at;
  final PlotPromise promise;
  final List<Rung> rungs;
  final List<CurvePoint> curve;
  final List<PlotUnit> units;
  final List<PlanChapter> chapters;

  factory PlotProgram.fromJson(Map<String, Object?> j) => PlotProgram(
        version: _i(j['version'], 1),
        chaptersTotal: _i(j['chapters_total']),
        model: _s(j['model']),
        at: _i(j['at']),
        promise: PlotPromise.fromJson(_m(j['promise'])),
        rungs: [for (final r in (j['rungs'] as List?) ?? const []) Rung.fromJson(_m(r))],
        curve: [
          for (final c in (j['curve'] as List?) ?? const []) CurvePoint.fromJson(_m(c)),
        ],
        units: [for (final u in (j['units'] as List?) ?? const []) PlotUnit.fromJson(_m(u))],
        chapters: [
          for (final c in (j['chapters'] as List?) ?? const []) PlanChapter.fromJson(_m(c)),
        ],
      );

  Map<String, Object?> toJson() => {
        'version': version,
        'chapters_total': chaptersTotal,
        'model': model,
        'at': at,
        'promise': promise.toJson(),
        'rungs': [for (final r in rungs) r.toJson()],
        'curve': [for (final c in curve) c.toJson()],
        'units': [for (final u in units) u.toJson()],
        'chapters': [for (final c in chapters) c.toJson()],
      };

  PlanChapter? chapterAt(int n) {
    for (final c in chapters) {
      if (c.n == n) return c;
    }
    return null;
  }

  /// 这一章落在哪个单元上。按「起始章号 + 占几章」的区间判定，
  /// 判定不出就返回 null（**不做就近猜测** —— 猜错会让写手照错单元写）。
  PlotUnit? unitAt(int n) {
    for (final u in units) {
      final from = u.chapterNo;
      if (from == 0) continue;
      if (n >= from && n < from + u.chapters) return u;
    }
    return null;
  }

  /// 这一章要写进 `Chapter.beats` 的字符串（带环标签）。
  List<String> beatsFor(int n) {
    final c = chapterAt(n);
    if (c == null) return const [];
    return [for (final b in c.beats) b.tagged];
  }

  /// 给写手看的「本章程式卡」。
  ///
  /// 与 beats 的分工：beats 是**这一章发生的几件事**，卡是**这些事背后的因果链**
  /// （尤其 misread / cost / witness —— 它们常常不单独成 beat，却是爽点成不成立的关键）。
  /// 所以两个都要给，缺一个写手就会把打脸写成"他突然很强"。
  String cardFor(int n) {
    final u = unitAt(n);
    if (u == null) return '';
    final c = chapterAt(n);
    final buf = StringBuffer()
      ..writeln('【本章剧情程式】${plotTypeCn[u.type] ?? u.type}'
          '${u.stage.isEmpty ? '' : ' · ${u.stage}'}'
          '${u.rung > 0 ? ' · 第 ${u.rung} 层对手' : ''}')
      ..writeln('落差（别写成"他很落魄"，要给凭证）：${u.setup}')
      ..writeln('误判（对手的依据，别把他写成傻子）：${u.misread}')
      ..writeln('引爆（当众，写清在场有谁）：${u.trigger}')
      ..writeln('兑现（写成具体动作，不许写"展现实力/气势一变/深不可测"）：${u.payoff}')
      ..writeln('代价（必须落到正文里，无代价的强等于爽感贬值）：${u.cost}')
      ..writeln('见证（要有人当场改口）：${u.witness}')
      ..writeln('收益（可记账，不要写"声望大增"）：${u.gain}')
      ..writeln('钩子（这一章末尾要留下的更强压力）：${u.hook}');
    if (c != null && c.beats.isNotEmpty) {
      buf.writeln('本章落点：'
          '${c.beats.map((b) => '〔${plotRingCn[b.ring] ?? b.ring}〕${b.text}').join(' → ')}');
    }
    if (c != null && c.hold) {
      buf.writeln('这一章是「憋章」：只压不爽，但最后一句必须留下钩子或引爆点，不能停在无张力的地方。');
    }
    return buf.toString().trimRight();
  }

  String get digest => [
        if (promise.promise.isNotEmpty) '卖点 ${promise.promise}',
        '对手 ${rungs.length} 层',
        '曲线 ${curve.length} 点',
        '程式 ${units.length} 个',
        '章节 ${chapters.length} 章',
      ].join(' · ');
}

/// 落盘。**整份覆盖写**：程式是可重算的推导产物，没有合并语义。
class PlotStore {
  PlotStore(this.root);

  final String root;

  String pathOf(String pid) => joinPath([root, pid, 'plot', 'program.json']);

  PlotProgram? load(String pid) {
    final f = File(pathOf(pid));
    if (!f.existsSync()) return null;
    try {
      final v = jsonDecode(readText(f));
      if (v is! Map) return null;
      return PlotProgram.fromJson(v.map((k, x) => MapEntry('$k', x)));
    } catch (_) {
      // 读坏了当没有 —— 但下面的 save 会整份覆盖，不会把半截数据留在盘上
      return null;
    }
  }

  void save(String pid, PlotProgram p) {
    final f = File(pathOf(pid))..parent.createSync(recursive: true);
    final tmp = File('${f.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(p.toJson()),
        flush: true);
    try {
      tmp.renameSync(f.path);
    } on FileSystemException {
      // Windows 上目标可能被读端短暂占用：退回直接覆盖，不留下孤儿 tmp
      f.writeAsStringSync(tmp.readAsStringSync(), flush: true);
      try {
        tmp.deleteSync();
      } catch (_) {}
    }
  }
}

/// 写作层的便捷入口：按章 id 取「本章程式卡」。
///
/// **任何异常都返回空串** —— 剧情程式是增强项，它缺席、文件坏了、章号对不上，
/// 都不能让一次写作失败。这一点和 `review_prose` 的 `score=-1` 是同一条规矩：
/// 增强层不许把主链路拖下水。
String plotCardFor(String projectsRoot, Project book, String chapterId) {
  if (chapterId.isEmpty) return '';
  final ordered = book.ordered();
  final i = ordered.indexWhere((c) => c.id == chapterId);
  if (i < 0) return '';
  try {
    final p = PlotStore(projectsRoot).load(book.id);
    return p?.cardFor(i + 1) ?? '';
  } catch (_) {
    return '';
  }
}
