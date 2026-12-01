// 文风档案自检：`dart run bin/styletest.dart`
//
// 重点不是「算得对不对」，是**原版那四个缺陷有没有被修掉**：
// 特别是 tics —— 原版只在角色名恰好 3 个字时生效，两个字的主角会让它静默失效。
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

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

void main() {
  // ---------------- tics：原版的 bug 在这里

  // 两个字的名字 + 单字动词 + 标点 —— 原版 `len(w)-len(n)==1` 恒不成立，永远抓不到
  final two = analyzeStyle([
    '陈屿站，没说话。林知夏看，窗外的雨小了。'
        '陈屿站，把手插进口袋。她没动。'
        '陈屿站，转身走了。'
  ], characterNames: ['陈屿', '林知夏']);
  check('两个字的名字也能抓到 tics', two.tics.contains('陈屿站'), '${two.tics}');

  // 三个字的名字：原版唯一能工作的场景，不能改坏
  final three = analyzeStyle([
    '林知夏走，门开了。林知夏走，雨进来了。林知夏走，屋里黑了。'
  ], characterNames: ['林知夏']);
  check('三个字的名字照样抓', three.tics.contains('林知夏走'), '${three.tics}');

  // 「站着」是双字动词，不该被当成句式模板
  final dbl = analyzeStyle([
    '陈屿站着。陈屿站着。陈屿站着没动。'
  ], characterNames: ['陈屿']);
  check('「站着」不算 tics', dbl.tics.isEmpty, '${dbl.tics}');

  // 只出现两次还不够（阈值 3）
  final few = analyzeStyle([
    '陈屿站，陈屿站。她没动，雨还在下。'
  ], characterNames: ['陈屿']);
  check('次数不够不算 tics', few.tics.isEmpty, '${few.tics}');

  // 不传角色名时 tics 必然为空 —— 这是原版最隐蔽的失效方式（静默返回空表）
  final noNames = analyzeStyle(['陈屿站，陈屿站，陈屿站。']);
  check('不给角色名就没有 tics', noNames.tics.isEmpty);

  // ---------------- 段落：按空行切，不是单换行
  final para = analyzeStyle(['第一段第一行\n第一段第二行\n\n第二段']);
  check('段落按空行切（段内软换行不拆段）',
      (para.avgParagraph - 8).abs() < 1.2, '${para.avgParagraph}');

  // ---------------- 样本不足：宁可不说，也别用一两个句子定调
  eq('样本不足不生成锚点', analyzeStyle(['他走了。']).promptBlock(), '');

  // ---------------- 锚点本身
  const line = '“你回来了。”他说，声音很低。她推开门，雨声灌进来，'
      '檐下的水一排排落在石阶上，碎成白的。';
  final big = List.filled(20, line).join('\n\n');
  final prof = analyzeStyle([big], characterNames: ['他']);
  final block = prof.promptBlock();

  check('锚点里有平均句长', block.contains('平均句长'), block);
  check('锚点里有对话占比', block.contains('对话段占'), block);
  check('锚点用数字不用形容词', RegExp(r'\d').hasMatch(block), block);
  check('锚点带「照着这个手感写」', block.contains('照着这个手感写'));
  check('有句长起伏（标准差 > 0）', prof.stdSentence > 0, '${prof.stdSentence}');
  check('对话段占比算得出来', prof.dialogueRatio > 0, '${prof.dialogueRatio}');

  // ---------------- 口癖
  check('口癖都是四字', prof.phrases.every((p) => p.length == 4), '${prof.phrases}');
  final withName = analyzeStyle(
      [List.filled(8, '陈屿把账本合上，塞进灶膛。「别看了。」她说。').join('\n\n')],
      characterNames: ['陈屿']);
  check('人名不进口癖',
      withName.phrases.every((p) => !p.contains('陈屿')), '${withName.phrases}');

  // ---------------- 人物内核四件：落盘要能回读
  final c = Character(
    id: 'c1',
    name: '陈屿',
    want: '拿回被抹掉的工龄',
    need: '承认自己不是受害者',
    flaw: '一被质疑就先发火',
    wound: '父亲当年被厂里辞退，一声没吭',
  );
  final back = Character.fromJson(c.toJson());
  eq('want 能落盘回读', back.want, '拿回被抹掉的工龄');
  eq('need 能落盘回读', back.need, '承认自己不是受害者');
  eq('flaw 能落盘回读', back.flaw, '一被质疑就先发火');
  eq('wound 能落盘回读', back.wound, '父亲当年被厂里辞退，一声没吭');

  // ---------------- 上下文里要能看见「想要什么」
  final book = Project(id: 'b1', premise: '旧厂房。');
  book.characters.add(c);
  final pack = assemble(book, task: 'write');
  check('角色块里带上了 want', pack.userText.contains('拿回被抹掉的工龄'),
      pack.userText);

  // 锚点走 system，不走 user 块 —— 它是「怎么写」的长期约束
  final withStyle = assemble(book, task: 'write', styleAnchor: block);
  check('文风锚点进 system', withStyle.system.contains('文风锚点'));
  check('文风锚点不占上下文块',
      !withStyle.userText.contains('文风锚点'), withStyle.userText);

  if (_fails.isEmpty) {
    stdout.writeln('文风档案 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
