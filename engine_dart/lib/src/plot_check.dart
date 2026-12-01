/// 剧情程式的**闸门**：模型交回来的东西先过这里，不合格就打回重排。
///
/// 为什么必须有这一层：提示词写"要有低谷"它也会交一份没有低谷的，
/// 而且**看起来完全正常** —— 十个点都在 5-7 分之间，读起来"也没那么差"。
/// 平淡不是一眼能看出来的错误，所以只能用规则数出来。
///
/// 每条规则都对应一个具体的平淡成因，注释里写清是哪一条：
/// - 曲线没有深谷 → 后面的爽点没有落差可比，读者不觉得爽
/// - 峰前没蓄力 → 凭空爽，读者知道是作者在给
/// - 缺 cost → 金手指无代价，赢十次和赢一次一样便宜
/// - 缺 witness → 打脸没有观众，等于自嗨
/// - 相邻同 type → 套路被认出来，同类桥段全部失效
/// - 憋章超配额 → 一路憋，读者跑了
///
/// 这一层不碰 IO、不碰模型，纯函数，可单测（`bin/plot_test.dart`）。
library;

import 'plot_model.dart';

class PlotIssue {
  PlotIssue(this.code, this.where, this.message, {this.blocking = true});

  /// 规则代号，回灌提示词时用它指认问题（比复述一整句便宜）。
  final String code;

  /// 出问题的位置：`曲线第3点` / `单元u2` / `第7章`。
  final String where;
  final String message;
  final bool blocking;

  String get line => '$code $where：$message';

  Map<String, Object?> toJson() =>
      {'code': code, 'where': where, 'message': message, 'blocking': blocking};
}

class PlotReport {
  PlotReport(List<PlotIssue> issues) : issues = issues;

  final List<PlotIssue> issues;

  List<PlotIssue> get blocking => [for (final i in issues) if (i.blocking) i];

  bool get ok => blocking.isEmpty;

  /// 打回时喂给模型的话。**只给 block 的**：把 warn 也塞进去会让它去改不该改的地方。
  String get paddle => blocking.isEmpty
      ? ''
      : '上一版没通过检查，下列问题必须改掉（改完重新输出完整 JSON）：\n'
          '${blocking.map((i) => '- ${i.line}').join('\n')}';

  String get digest {
    if (issues.isEmpty) return '通过：没有发现平淡项';
    final b = blocking;
    final warns = [for (final i in issues) if (!i.blocking) i];
    // **必须改的排前面**。以前按出现顺序取前 6 条，结果「不通过（1 条必须改）」
    // 下面列的全是提醒，真正挡路那条被挤掉了 —— 看的人只会以为系统在瞎报。
    return [
      b.isEmpty
          ? '通过（${warns.length} 条提醒）'
          : '不通过（${b.length} 条必须改，${warns.length} 条提醒）',
      for (final i in b.take(6)) '✗ ${i.line}',
      for (final i in warns.take(4)) '! ${i.line}',
    ].join('\n');
  }

  Map<String, Object?> toJson() => {
        'ok': ok,
        'blocking': blocking.length,
        'issues': [for (final i in issues) i.toJson()],
      };
}

/// 空洞词：出现就等于"没写具体动作"。
const List<String> _hollowPayoff = [
  '展现实力', '展现出了', '爆发', '碾压全场', '气势一变', '深不可测',
  '震惊全场', '全场震惊', '不容置疑', '强大气息', '散发', '威风凛凛',
];

/// 套话代价：写了等于没写代价。
const List<String> _hollowCost = [
  '一些力量', '些许', '略微', '一点点代价', '消耗了一些', '几乎没有代价',
];

/// 曲线闸门。`pts` 少于 2 个时不做判断（那不是曲线，是还没排）。
PlotReport checkCurve(List<CurvePoint> pts) {
  final out = <PlotIssue>[];
  if (pts.length < 2) {
    out.add(PlotIssue('C0', '曲线', '只有 ${pts.length} 个节点，排不出起伏'));
    return PlotReport(out);
  }
  if (pts.length < 6) {
    out.add(PlotIssue(
        'C1', '曲线', '只有 ${pts.length} 个节点，撑不起一本长篇的起伏（至少要 6 个）'));
  }

  final valleys = [
    for (var i = 0; i < pts.length; i++)
      if (pts[i].pressure >= 8) i
  ];
  final peaks = [
    for (var i = 0; i < pts.length; i++)
      if (pts[i].relief >= 8) i
  ];
  if (valleys.isEmpty) {
    out.add(PlotIssue('C2', '曲线',
        '没有一个点压到 8 分以上 —— 没有真低谷，后面的爽就没有落差可比'));
  }
  if (peaks.isEmpty) {
    out.add(PlotIssue('C3', '曲线',
        '没有一个点爽到 8 分以上 —— 全书没有名场面，读者记不住任何一章'));
  }

  // 连续四个点 pressure 单调不降：一路上升 = 一路平的紧张
  var run = 1;
  for (var i = 1; i < pts.length; i++) {
    run = pts[i].pressure >= pts[i - 1].pressure ? run + 1 : 1;
    if (run >= 4) {
      out.add(PlotIssue('C4', '曲线第${i + 1}点',
          '连续 4 个点压力只升不降，读者会麻 —— 中间要有一个真低谷或喘息'));
      break;
    }
  }

  // 峰前蓄力：爽点前面必须压过
  for (final i in peaks) {
    var best = 0;
    for (var k = (i - 2).clamp(0, pts.length - 1); k <= i; k++) {
      if (pts[k].pressure > best) best = pts[k].pressure;
    }
    if (best < 6) {
      out.add(PlotIssue('C5', '曲线第${i + 1}点',
          '这个爽点前两点内压力最高只有 $best，凭空爽 —— 先把他压到 6 分以上'));
      break;
    }
  }

  // 舞台不换：连续 5 点同一舞台
  for (var i = 4; i < pts.length; i++) {
    final st = pts[i].stage;
    if (st.isEmpty) continue;
    var same = true;
    for (var k = i - 4; k <= i; k++) {
      if (pts[k].stage != st) same = false;
    }
    if (same) {
      out.add(PlotIssue('C6', '曲线第${i + 1}点',
          '连续 5 个点都在「$st」，格局会塌成单一场景，换个舞台'));
      break;
    }
  }

  // 开篇压太狠：读者还不认识他，压不动
  if (pts.first.pressure >= 8) {
    out.add(PlotIssue('C7', '曲线第1点', '开篇就压到 ${pts.first.pressure} 分，读者还没代入，压不动',
        blocking: false));
  }

  // 全平：所有点 pressure 极差 ≤ 2 且 relief 极差 ≤ 2
  final ps = [for (final p in pts) p.pressure]..sort();
  final rs = [for (final p in pts) p.relief]..sort();
  if (ps.last - ps.first <= 2 && rs.last - rs.first <= 2) {
    out.add(PlotIssue('C8', '曲线',
        '整条曲线起伏不超过 2 分（压 ${ps.first}-${ps.last} / 爽 ${rs.first}-${rs.last}），'
            '这就是"平淡如水"的样子'));
  }
  return PlotReport(out);
}

/// 单元闸门。`cast` 是人物表里的名字，用来挡"编造见证人"。
PlotReport checkUnits(List<PlotUnit> units,
    {List<String> cast = const [],
    String protagonist = '',
    int chaptersTotal = 0}) {
  final out = <PlotIssue>[];
  if (units.isEmpty) {
    out.add(PlotIssue('U0', '单元', '一个单元都没有'));
    return PlotReport(out);
  }

  for (var i = 0; i < units.length; i++) {
    final u = units[i];
    final at = '单元${u.id.isEmpty ? '#${i + 1}' : u.id}';
    final missing = u.missingRings;
    if (missing.isNotEmpty) {
      out.add(PlotIssue('U1', at,
          '缺环 ${missing.map((r) => plotRingCn[r] ?? r).join('/')} —— 缺环不等于节奏快，只等于这一段是空的'));
    }
    if (u.type.isNotEmpty && !plotTypes.contains(u.type)) {
      out.add(PlotIssue('U2', at, 'type「${u.type}」不在十二种程式里'));
    }
    if (u.stage.isNotEmpty && !plotStages.contains(u.stage)) {
      out.add(PlotIssue('U3', at, 'stage「${u.stage}」不在七种舞台里', blocking: false));
    }
    if (u.cost.isNotEmpty) {
      for (final w in _hollowCost) {
        if (u.cost.contains(w)) {
          out.add(PlotIssue('U4', at, '代价写成「$w」等于没写代价 —— 无代价的强就是爽感贬值'));
          break;
        }
      }
    }
    for (final w in _hollowPayoff) {
      if (u.payoff.contains(w)) {
        out.add(PlotIssue('U5', at,
            'payoff 用了「$w」—— 这是形容词不是动作。改成"他把什么东西按在什么地方"'));
        break;
      }
    }
    final wn = u.witnessName;
    if (u.witness.isNotEmpty) {
      if (wn.isEmpty) {
        out.add(PlotIssue('U6', at, 'witness 没写成「名字：他改口的那一句」'));
      } else if (protagonist.isNotEmpty && wn == protagonist) {
        out.add(PlotIssue('U7', at, 'witness 是主角自己 —— 自己见证自己不算见证'));
      } else if (cast.isNotEmpty && !cast.any((c) => c == wn)) {
        out.add(PlotIssue('U8', at, 'witness「$wn」不在人物表里',
            blocking: false));
      }
    }
    // 单元越界：排在计划章节之外的单元永远落不到章上，不是"缺环"，是排多了
    if (chaptersTotal > 0 && u.chapterNo > chaptersTotal) {
      out.add(PlotIssue('U12', at,
          '排在第 ${u.chapterNo} 章，超出计划的 $chaptersTotal 章',
          blocking: false));
    }
    if (u.gain.contains('声望') || u.gain.contains('威名') || u.gain.contains('名声大')) {
      out.add(PlotIssue('U9', at, 'gain 写成「${u.gain}」不可记账，改成地契/铺子/人情/人手',
          blocking: false));
    }
  }

  // 相邻同 type：套路被认出来
  for (var i = 1; i < units.length; i++) {
    if (units[i].type.isNotEmpty && units[i].type == units[i - 1].type) {
      out.add(PlotIssue('U10', '单元${units[i].id}',
          '和上一个单元都是「${plotTypeCn[units[i].type] ?? units[i].type}」，'
              '读者会认出套路，换一种翻盘方式'));
    }
  }

  // 对手层级应递增：倒挂说明"打完小的又回去打更小的"
  var peak = 0;
  for (final u in units) {
    if (u.rung > 0 && u.rung < peak) {
      out.add(PlotIssue('U11', '单元${u.id}',
          '对手层级从第 $peak 层退回第 ${u.rung} 层，压迫感往下走',
          blocking: false));
    }
    if (u.rung > peak) peak = u.rung;
  }
  return PlotReport(out);
}

/// 摊章闸门。`chaptersTotal` 是计划的总章数，用来查漏。
PlotReport checkChapters(List<PlanChapter> chapters,
    {int chaptersTotal = 0, List<PlotUnit> units = const []}) {
  final out = <PlotIssue>[];
  if (chapters.isEmpty) {
    out.add(PlotIssue('H0', '摊章', '一章都没摊'));
    return PlotReport(out);
  }

  for (final c in chapters) {
    final at = '第${c.n}章';
    if (c.beats.isEmpty) {
      out.add(PlotIssue('H1', at, '没有 beat，这一章不存在'));
      continue;
    }
    if (c.rings.length < 3) {
      out.add(PlotIssue('H2', at,
          '只覆盖 ${c.rings.length} 个环（${c.rings.map((r) => plotRingCn[r] ?? r).join('/')}），'
              '少于 3 环的章等于什么都没发生',
          blocking: !c.hold));
    }
    if (c.beats.length > 6) {
      out.add(PlotIssue('H3', at,
          '${c.beats.length} 条 beat 偏多：分段写作时每段会分到 3-4 个点，'
              '检查是不是每条都真有戏（收益/代价可以并进同一条）',
          blocking: false));
    }
    // 同一章里所有 beat 强度都一样 = 没有轻重
    final its = {for (final b in c.beats) b.intensity};
    if (its.length == 1 && c.beats.length >= 3) {
      out.add(PlotIssue('H4', at, '所有 beat 强度都是 ${its.first}，没有轻重之分',
          blocking: false));
    }
  }

  // 每个单元的 payoff 必须落进某一章，否则这个单元根本没兑现
  for (final u in units) {
    if (u.payoff.isEmpty) continue;
    final from = u.chapterNo;
    final to = from + u.chapters - 1;
    // 越界单元由上面的 U12 报（那是"排多了"，不是"没兑现"）。
    // 在这里报 H5 会造成一种很糟的误判：明明只是多排了一个单元，
    // 却被说成"这个单元没有兑现"。
    if (chaptersTotal > 0 && from > chaptersTotal) continue;
    final landed = chapters.any((c) =>
        c.n >= from && c.n <= to && c.rings.contains('payoff'));
    if (!landed) {
      out.add(PlotIssue('H5', '单元${u.id}',
          'payoff 没落到第 $from-$to 章任何一章的 beat 里 —— 这个单元没有兑现，读者白等'));
    }
  }

  final holds = chapters.where((c) => c.hold).length;
  if (chapters.length >= 5 && holds > chapters.length * 0.3) {
    out.add(PlotIssue('H6', '摊章',
        '憋章 $holds/${chapters.length} 章，超过三成 —— 一路憋，读者会走'));
  }

  if (chaptersTotal > 0) {
    final covered = chapters.map((c) => c.n).where((n) => n > 0).toSet();
    final missing = [
      for (var i = 1; i <= chaptersTotal; i++)
        if (!covered.contains(i)) i
    ];
    if (missing.length > chaptersTotal * 0.2) {
      out.add(PlotIssue('H7', '摊章',
          '有 ${missing.length}/$chaptersTotal 章没有 beat（如 ${missing.take(5).join('、')}）',
          blocking: false));
    }
  }
  return PlotReport(out);
}

/// 三关一起过。
PlotReport checkProgram(PlotProgram p,
    {List<String> cast = const [], String protagonist = ''}) {
  return PlotReport([
    ...checkCurve(p.curve).issues,
    ...checkUnits(p.units, cast: cast, protagonist: protagonist).issues,
    ...checkChapters(p.chapters,
            chaptersTotal: p.chaptersTotal, units: p.units)
        .issues,
  ]);
}
