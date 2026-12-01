// 真机探针：**剧情程式五步推导到底交不交得出"不平"的程式**。
//
// 判据不是"看起来像不像爽文"，是四条能数出来的：
//   1. 曲线有没有真低谷（≤2 分）和真高潮（≥8 分）
//   2. 每个单元的七环是否齐全（尤其 cost / witness —— 缺了就是流水账）
//   3. 相邻单元的 type 是否重复（重复 = 套路被认出来）
//   4. 闸门（plot_check）最终过不过
//
// 跑法：
//   dart run tool/_plot_live.dart ../.runtime/plot-probe 10
//
// 用隔离的 home（不复用 .runtime 的 usage.jsonl），只把密钥目录拷过去。
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/models.dart';
import '../lib/src/paths.dart';
import '../lib/src/plot_check.dart';
import '../lib/src/plot_engine.dart';
import '../lib/src/plot_model.dart';
import '../lib/src/runtime.dart' show UsageLog;

const _premise = '''
江城，主角顾长庚自幼被顾家送去青云观随一位老道士长大，十八岁那年老道士让他下山，
回本家完婚。顾家是本地做建材起家的二流世家，早年受顾长庚父亲恩惠才立住脚。
如今顾家嫌他是"山里来的野道士"，要退婚，把女儿许给了市里更有势力的周家。
没人知道顾长庚在山上学的不是画符，是看地脉、辨病灶、断生死的那一套本事。
''';

const _chars = [
  ('顾长庚', '主角', '话少，先看再动；被人轻视时不辩解，只把事做出来'),
  ('顾守拙', '配角', '顾家族长，当年受恩于顾父，如今怕周家，嘴上软'),
  ('柳氏', '配角', '二房当家，退婚的推手，最怕家丑外扬'),
  ('周砚山', '对手', '周家家主，做土方生意，手里有区里的关系'),
  ('苏婉', '配角', '周家表亲，开中医馆，第一个看出顾长庚手段的人'),
  ('钱伯', '配角', '顾家老仆，唯一还记得旧恩的人'),
];

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/plot-probe' : args.first).absolute.path;
  Paths.homeOverride = home;
  Paths.ensureDirs();
  _seedKeys();

  final chapters = args.length > 1 ? int.tryParse(args[1]) ?? 10 : 10;
  final modelRef =
      args.length > 2 ? args[2] : 'jethub/buddy/deepseek-v4.1-flash';

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(
    registry: reg,
    usage: UsageLog('${Paths.data}/usage.jsonl'),
  );

  final book = Project(
    id: 'probe-plot',
    title: '下山',
    genre: '都市异能 / 退婚流 / 医术',
    premise: _premise.trim(),
    characters: [
      for (var i = 0; i < _chars.length; i++)
        Character(
          id: 'c${i + 1}',
          name: _chars[i].$1,
          role: _chars[i].$2,
          desc: _chars[i].$3,
          identity: _chars[i].$3,
          want: _chars[i].$2 == '主角' ? '把退掉的婚书原样退回去' : '',
          speech: _chars[i].$3,
        ),
    ],
    chapters: [
      for (var i = 0; i < chapters; i++)
        Chapter(id: 'ch${'${i + 1}'.padLeft(3, '0')}', title: '', order: i),
    ],
  );

  final sw = Stopwatch()..start();
  print('=== 剧情程式推导（$chapters 章 · $modelRef）===');
  final build = await PlotEngine(llm: llm, root: Paths.projects).build(
    book: book,
    chapters: chapters,
    modelRef: modelRef,
    onStep: (_, note) => print('  $note'),
  );
  llm.close();
  print('耗时 ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');

  final p = build.program;
  if (p == null) {
    print('✗ 没排成：${build.error}');
    exit(2);
  }

  print('\n--- 卖点 ---\n${p.promise.line}');
  print('\n--- 对手塔 ---');
  for (final r in p.rungs) {
    print('  ${r.line}');
  }
  print('\n--- 张力曲线 ---');
  for (final c in p.curve) {
    print('  ${c.at.padRight(6)} 压${'${c.pressure}'.padLeft(2)} 爽${'${c.relief}'.padLeft(2)}'
        ' ${c.stage} · ${c.label}');
  }
  final bars = p.curve
      .map((c) => c.relief >= 8 ? '▲' : (c.pressure >= 8 ? '▼' : '·'))
      .join();
  print('  形状 $bars');

  print('\n--- 程式单元 ---');
  for (final u in p.units) {
    print('  [${u.id}] ${plotTypeCn[u.type] ?? u.type} · ${u.stage} · 第${u.rung}层 · ${u.chapters}章'
        ' · 缺环 ${u.missingRings.isEmpty ? '无' : u.missingRings.join('/')}');
    print('    落差 ${u.setup}');
    print('    误判 ${u.misread}');
    print('    兑现 ${u.payoff}');
    print('    代价 ${u.cost}');
    print('    见证 ${u.witness}');
    print('    收益 ${u.gain}');
    print('    钩子 ${u.hook}');
  }

  print('\n--- 前 3 章落点 ---');
  for (var n = 1; n <= 3 && n <= chapters; n++) {
    final c = p.chapterAt(n);
    if (c == null) continue;
    print('  第$n章 ${c.title}${c.hold ? '（憋章）' : ''} 环=${c.rings.join('/')}');
    for (final b in c.beats) {
      print('    ${b.tagged}');
    }
  }

  final rep = checkProgram(p,
      cast: [for (final c in book.characters) c.name], protagonist: '顾长庚');
  print('\n--- 闸门 ---\n${rep.digest}');
  print('\n--- 第1章程式卡（写手实际拿到的）---\n${p.cardFor(1)}');
  print('\n落盘：${PlotStore(Paths.projects).pathOf(book.id)}');

  exit(rep.ok ? 0 : 3);
}

/// 把真实密钥与厂商声明拷进隔离 home —— 不写回 `.runtime`，避免污染它的 usage 账。
///
/// **厂商声明也要拷**：`engine/providers/jethub.json` 是骨架版，真正的模型清单
/// （`buddy/deepseek-v4.1-flash` 之类）在 `.runtime/providers/` 里。
/// 只拷密钥不拷声明，会得到一句 `模型不存在`，而密钥明明是好的。
void _seedKeys() {
  final src = Directory('../.runtime/data/config/key');
  final dst = Directory(Paths.keyDir);
  if (src.existsSync()) {
    dst.createSync(recursive: true);
    for (final f in src.listSync().whereType<File>()) {
      final to = File('${dst.path}/${f.uri.pathSegments.last}');
      if (!to.existsSync()) f.copySync(to.path);
    }
  }
  final pSrc = Directory('../.runtime/providers');
  final pDst = Directory('${Paths.home}/providers');
  if (!pSrc.existsSync()) return;
  pDst.createSync(recursive: true);
  for (final f in pSrc.listSync().whereType<File>()) {
    if (!f.path.endsWith('.json')) continue;
    final to = File('${pDst.path}/${f.uri.pathSegments.last}');
    if (!to.existsSync()) f.copySync(to.path);
  }
}
