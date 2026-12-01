// 剧情程式的纯函数验收。跑 `dart run bin/plot_test.dart`（不花钱、不联网）。
//
// 钉的是「平淡」这件事能不能被**数出来**：
//   1. 一条全在 5-7 分之间的曲线，必须被判成平淡（C2/C3/C8）
//   2. 一路上升的曲线必须被拦（C4）—— 那是最像"节奏紧凑"的假象
//   3. 爽点前没蓄力必须被拦（C5）
//   4. 缺代价、缺见证、payoff 写成形容词，必须被拦（U1/U5）
//   5. 相邻同 type 必须被拦（U10）
//   6. 一章只覆盖两环、payoff 没落进任何一章，必须被拦（H2/H5）
//   7. 合格的程式必须真的通过（否则闸门会变成"全都打回"）
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

bool _has(PlotReport r, String code) => r.issues.any((i) => i.code == code);

CurvePoint _p(int ch, int pressure, int relief,
        {String stage = '家族', String label = '节点'}) =>
    CurvePoint(
        at: '第$ch章',
        label: label,
        pressure: pressure,
        relief: relief,
        stage: stage,
        rung: 1,
        shape: pressure > 6 ? '压' : '爆');

PlotUnit _u(String id,
        {String type = 'misread_slap',
        int rung = 1,
        String stage = '家族',
        String setup = '他兜里只剩三枚铜板，婚书被退回，封皮撕了一半',
        String misread = '二房管事看见他被退婚，认定他这辈子翻不了身，敢当众使唤他',
        String trigger = '族宴上，管事让他给满桌人斟酒，当着一屋子人的面叫他的旧称呼',
        String payoff = '他把斟满的酒放下，抽回管事手里的对牌，念出对牌背面的族长私印',
        String cost = '当天夜里被人堵在巷口，左肋挨了一刀，三天没能起身',
        String witness = '周守拙：我方才说错了话，这杯我敬你',
        String gain = '东街三间铺子的地契和一份账册',
        String hook = '对牌的事传到县衙，主簿派人来问这块牌子是从哪儿来的',
        int chapters = 2,
        String at = '第1章'}) =>
    PlotUnit(
      id: id,
      at: at,
      type: type,
      stage: stage,
      rung: rung,
      setup: setup,
      misread: misread,
      trigger: trigger,
      payoff: payoff,
      cost: cost,
      witness: witness,
      gain: gain,
      hook: hook,
      chapters: chapters,
    );

PlanBeat _b(String ring, String text, [int i = 3]) =>
    PlanBeat(ring: ring, text: text, intensity: i);

PlanChapter _c(int n, List<PlanBeat> beats, {bool hold = false, String title = '夜雨'}) =>
    PlanChapter(n: n, title: title, purpose: '推进', hold: hold, beats: beats);

void main() {
  // ---------------------------------------------------------------- 曲线
  {
    // 典型"平淡如水"：十个点全在 5-7 之间，哪一章都不难受，哪一章都不爽
    final flat = [
      for (var i = 0; i < 10; i++)
        _p(i + 1, 5 + (i % 3), 5 + ((i + 1) % 3), label: '日常')
    ];
    final r = checkCurve(flat);
    check('平淡曲线：判不通过', !r.ok);
    check('平淡曲线：抓到没有真低谷 C2', _has(r, 'C2'));
    check('平淡曲线：抓到没有真高潮 C3', _has(r, 'C3'));
    check('平淡曲线：抓到整体起伏 ≤2 分 C8', _has(r, 'C8'));
  }
  {
    // 一路上升 —— 最容易被误认为"节奏紧凑"的假象
    final rising = [
      _p(1, 2, 3), _p(2, 4, 4), _p(3, 5, 4), _p(4, 6, 5),
      _p(5, 7, 6), _p(6, 9, 9), _p(7, 9, 9), _p(8, 10, 9),
    ];
    final r = checkCurve(rising);
    check('单调上升：抓到 C4', _has(r, 'C4'));
  }
  {
    // 凭空爽：前面没压过，第 5 章直接给 9 分高潮
    final noCharge = [
      _p(1, 2, 2), _p(2, 3, 3), _p(3, 3, 3), _p(4, 3, 9),
      _p(5, 2, 3), _p(6, 9, 4), _p(7, 3, 2), _p(8, 4, 8),
    ];
    final r = checkCurve(noCharge);
    check('峰前无蓄力：抓到 C5', _has(r, 'C5'));
  }
  {
    // 合格的曲线：憋 - 爆 - 换舞台 - 更狠的憋
    final good = [
      _p(1, 3, 2, stage: '市井'),
      _p(4, 8, 2, stage: '市井'),
      _p(7, 3, 9, stage: '市井'),
      _p(11, 4, 3, stage: '家族'),
      _p(14, 9, 2, stage: '家族'),
      _p(17, 3, 9, stage: '家族'),
      _p(21, 5, 3, stage: '朝堂'),
      _p(24, 9, 3, stage: '朝堂'),
      _p(27, 2, 10, stage: '擂台'),
    ];
    final r = checkCurve(good);
    check('合格曲线：通过', r.ok, r.digest);
  }

  // ---------------------------------------------------------------- 单元
  {
    final r1 = _u('u1');
    final r2 = _u('u2', type: 'identity_reveal', rung: 2, at: '第3章');
    final ok = checkUnits([r1, r2], cast: ['周守拙', '顾长庚'], protagonist: '顾长庚');
    check('合格单元：通过', ok.ok, ok.digest);
  }
  {
    // 缺代价 + payoff 写成形容词 + 相邻同 type，全都要被抓
    final bad1 = _u('u1', cost: '');
    final bad2 = _u('u2', payoff: '他展现实力，气势一变，全场震惊', at: '第3章');
    final r = checkUnits([bad1, bad2], protagonist: '顾长庚');
    check('单元缺代价：抓到 U1', _has(r, 'U1'));
    check('payoff 写形容词：抓到 U5', _has(r, 'U5'));
    check('相邻同 type：抓到 U10', _has(r, 'U10'));
  }
  {
    final selfWitness = _u('u1', witness: '顾长庚：我早说过了');
    final r = checkUnits([selfWitness], protagonist: '顾长庚');
    check('自己见证自己：抓到 U7', _has(r, 'U7'));
  }
  {
    final noWitness = _u('u1', witness: '');
    final r = checkUnits([noWitness], protagonist: '顾长庚');
    check('没有见证：抓到 U1', _has(r, 'U1'));
  }
  {
    final hollow = _u('u1', cost: '消耗了一些力量');
    final r = checkUnits([hollow], protagonist: '顾长庚');
    check('空话代价：抓到 U4', _has(r, 'U4'));
  }
  {
    final badType = _u('u1', type: '随便打脸');
    final r = checkUnits([badType], protagonist: '顾长庚');
    check('非法 type：抓到 U2', _has(r, 'U2'));
  }

  // ---------------------------------------------------------------- 摊章
  {
    // 一章只有 setup + misread = 什么都没发生
    final thin = [
      _c(1, [_b('setup', '他被退婚'), _b('misread', '管事当他没出息')]),
    ];
    final r = checkChapters(thin, chaptersTotal: 1);
    check('两环章：抓到 H2', _has(r, 'H2'));
  }
  {
    // 三环齐全、但单元的 payoff 一个字都没落到章里
    final u = _u('u1', chapters: 2);
    final chs = [
      _c(1, [_b('setup', '被退婚'), _b('misread', '管事轻视'), _b('trigger', '族宴斟酒')]),
      _c(2, [_b('cost', '挨刀'), _b('witness', '周守拙改口'), _b('gain', '地契')]),
    ];
    final r = checkChapters(chs, chaptersTotal: 2, units: [u]);
    check('payoff 没落章：抓到 H5', _has(r, 'H5'));
  }
  {
    // 憋章超配额
    final chs = [
      for (var i = 1; i <= 6; i++)
        _c(i, [
          _b('setup', '又被压一头'),
          _b('misread', '对方看轻他'),
          _b('hook', '更强的对手注意到他'),
        ], hold: true)
    ];
    final r = checkChapters(chs, chaptersTotal: 6);
    check('憋章超配额：抓到 H6', _has(r, 'H6'));
  }
  {
    final chs = [
      _c(1, [_b('setup', '被退婚'), _b('misread', '管事轻视'), _b('trigger', '族宴斟酒', 4)]),
      _c(2, [_b('payoff', '抽回对牌', 5), _b('witness', '周守拙改口', 4), _b('gain', '地契'), _b('hook', '县衙来人')]),
    ];
    final r = checkChapters(chs, chaptersTotal: 2, units: [_u('u1', chapters: 2)]);
    check('合格摊章：通过', r.ok, r.digest);
  }

  // ---------------------------------------------------------------- 串起来
  {
    final program = PlotProgram(
      chaptersTotal: 2,
      promise: PlotPromise(
          promise: '读者想看顾长庚在退婚的族宴上把婚书原样退回',
          standing: '他手里有族长私印',
          deficit: '亮一次身份就多一个想杀他的人',
          taboo: ['求人原谅']),
      rungs: [
        Rung(level: 1, who: '二房管事', holds: '采买权', whyScorn: '他管着全府的钱',
            beatenBy: '身份', cost: '得罪二房', leadsTo: 2, exits: '二房换了个管事'),
        Rung(level: 2, who: '周家主簿', holds: '县衙文书', whyScorn: '他手里有官府的册子',
            beatenBy: '规矩', cost: '被记档', leadsTo: 0, exits: '主簿被调走'),
      ],
      curve: [
        _p(1, 6, 2, stage: '家族'),
        _p(2, 8, 1, stage: '家族'),
        _p(4, 4, 9, stage: '家族'),
        _p(6, 5, 3, stage: '家族'),
        _p(9, 9, 2, stage: '朝堂'),
        _p(12, 3, 9, stage: '朝堂'),
        _p(15, 6, 4, stage: '擂台'),
      ],
      units: [_u('u1', chapters: 2)],
      chapters: [
        _c(1, [_b('setup', '被退婚'), _b('misread', '管事轻视'), _b('trigger', '族宴斟酒', 4)]),
        _c(2, [
          _b('payoff', '抽回对牌', 5),
          _b('cost', '夜里挨刀', 4),
          _b('witness', '周守拙改口', 4),
          _b('gain', '地契'),
          _b('hook', '县衙来人'),
        ]),
      ],
    );

    final rep = checkProgram(program,
        cast: ['周守拙', '顾长庚'], protagonist: '顾长庚');
    check('整份程式：闸门通过', rep.ok, rep.digest);

    // 落盘往返：整份 JSON 出去再读回来，关键字段不能丢
    final dir = Directory.systemTemp.createTempSync('plot_test_');
    try {
      final store = PlotStore(dir.path);
      store.save('p1', program);
      final back = store.load('p1');
      check('落盘往返：读得回来', back != null);
      check('落盘往返：单元数一致', back?.units.length == 1);
      check('落盘往返：witness 保留', back?.units.first.witness == program.units.first.witness);
      check('落盘往返：曲线分值保留',
          back?.curve.map((c) => '${c.pressure}/${c.relief}').join(',') ==
              '6/2,8/1,4/9,5/3,9/2,3/9,6/4');
      check('读不存在的书返回 null', store.load('nope') == null);
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }

    // beats 的环标签：写手靠它判断这一段的分量
    final beats = program.beatsFor(2);
    check('beatsFor：带环标签', beats.any((b) => b.startsWith('〔兑现·5〕')),
        beats.join(' | '));
    check('beatsFor：行数对', beats.length == 5);

    // 程式卡：七环要全在，缺一环写手就会把打脸写成"他突然很强"
    final card = program.cardFor(1);
    for (final k in ['落差', '误判', '引爆', '兑现', '代价', '见证', '收益', '钩子']) {
      check('程式卡含「$k」', card.contains(k));
    }
    check('程式卡：空章节返回空串', program.cardFor(99).isEmpty);

    // 单元区间判定：不许就近猜
    check('unitAt 命中区间内', program.unitAt(2)?.id == 'u1');
    check('unitAt 区间外返回 null', program.unitAt(3) == null);
  }

  // ---------------------------------------------------------------- 接线
  //
  // 这一段钉的是「程式到底有没有接进写作」—— 排得再好，接不上等于零。
  {
    final dir = Directory.systemTemp.createTempSync('plot_wire_');
    try {
      final store = ProjectStore(dir.path);
      final book = store.create('退婚', premise: '顾长庚被顾家退婚');
      for (var i = 0; i < 3; i++) {
        store.addChapter(book.id, '第${i + 1}章');
      }
      final fresh = store.get(book.id)!;
      final program = PlotProgram(
        chaptersTotal: 3,
        units: [_u('u1', chapters: 2), _u('u2', type: 'identity_reveal', at: '第3章', chapters: 1)],
        chapters: [
          _c(1, [_b('setup', '被退婚'), _b('misread', '管事轻视'), _b('trigger', '族宴斟酒', 4)]),
          _c(2, [_b('payoff', '抽回对牌', 5), _b('witness', '周守拙改口'), _b('gain', '地契')]),
          _c(3, [_b('payoff', '亮出师承', 5), _b('witness', '周砚山改口'), _b('hook', '府城来人')]),
        ],
      );
      PlotStore(dir.path).save(book.id, program);

      final ids = [for (final c in fresh.ordered()) c.id];
      final card = plotCardFor(dir.path, fresh, ids[0]);
      check('接线：第1章拿到程式卡', card.contains('落差') && card.contains('误判'),
          card.isEmpty ? '(空)' : card.substring(0, 20));
      check('接线：第2章拿到程式卡', plotCardFor(dir.path, fresh, ids[1]).contains('见证'));
      check('接线：章 id 不存在返回空串', plotCardFor(dir.path, fresh, 'nope').isEmpty);
      check('接线：空章 id 返回空串', plotCardFor(dir.path, fresh, '').isEmpty);

      // 委派写作路径的分段：**必须把章纲的点分进各段**（2026-11-20 修的那个 bug）
      final segs = planBeats(4000, points: program.beatsFor(2), seg: 2000);
      check('分段：切成 2 段', segs.length == 2);
      check('分段：每段都带章纲的点',
          segs.every((b) => b.points.isNotEmpty),
          segs.map((b) => b.points.length).join(','));
      check('分段：点不重不漏',
          segs.fold<int>(0, (n, b) => n + b.points.length) ==
              program.beatsFor(2).length);
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  // ---------------------------------------------------------------- 结果
  if (_fails.isEmpty) {
    print('剧情程式：$_pass/$_pass 通过');
    exit(0);
  }
  print('剧情程式：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
