// 自检 + 任务树自检：`dart run bin/tasktest.dart`
//
// 验两件事：
//   1. 三层自检**真的能抓到**不合格稿（抓不到就等于没有，人还是得逐字看）；
//   2. 任务树断点可续（每完成一步都落盘，重读后从没做完的那个节点接着走）。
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

const _nouns = ['雨', '风', '灯', '窗', '船', '街', '茶', '信', '刀', '火', '钟', '衣'];

/// 造一段"够长、够分段、不重复"的正文。
///
/// 要点：每个固定短语都不超过 11 字，且每 12 字内必有一个随段号变化的词 ——
/// 否则 12 字滑动窗口会撞上固定片段，被复读检测误伤。
String goodDraft(int paras) {
  final buf = StringBuffer('林知夏翻出那本旧账本，纸页发脆。\n\n');
  for (var i = 0; i < paras; i++) {
    final a = _nouns[i % _nouns.length];
    final b = _nouns[(i * 5 + 3) % _nouns.length];
    buf.writeln('第${i + 3}页写着$a。她数到${i * 2 + 5}。又翻一页，看见$b。'
        '把$b收好，合上账本，压住$a。');
    buf.writeln();
  }
  return buf.toString();
}

Project testBook() {
  final b = Project(id: 'b1', premise: '一个人回到旧宅。');
  b.characters.add(Character(id: 'c1', name: '林知夏', role: '主角'));
  b.characters.add(Character(id: 'c2', name: '陈屿', role: '配角'));
  return b;
}

Chapter testChapter({String pov = 'c1', List<String> cast = const [], List<String> debts = const []}) {
  final c = Chapter(id: 'ch001', title: '第一章', pov: pov);
  c.cast = [...cast];
  c.debts = [...debts];
  return c;
}

void main() {
  final book = testBook();
  final prev = '海上没有风，灯塔亮着，他把绳索绕了三圈，等潮水退下去才走。'
      '甲板上还留着昨天的鱼腥味，他没有回头。';

  // ---------------- 硬判据：每一条都要真的抓得到
  final short =
      auditDraft(book, testChapter(), '他走了。\n\n就这些。\n\n完。');
  check('抓得到字数不足', short.items.any((i) => i.code == 'length'));
  check('抓得到段落太少', short.items.any((i) => i.code == 'paragraphs'));
  check('字数不足是 blocking', short.blocking);

  final noPov = auditDraft(book, testChapter(), goodDraft(60));
  check('POV 在场时不报 pov', !noPov.items.any((i) => i.code == 'pov'),
      noPov.lines.join(' | '));

  final wrongPov = auditDraft(book, testChapter(pov: 'c2'), goodDraft(60));
  check('抓得到 POV 没出现', wrongPov.items.any((i) => i.code == 'pov'));

  final missDebt = auditDraft(book, testChapter(debts: ['黑账本']), goodDraft(60));
  check('抓得到伏笔没落', missDebt.items.any((i) => i.code == 'debt'));
  check('伏笔没落只提示不拦', !missDebt.blocking, missDebt.lines.join(' | '));

  final withDebt = auditDraft(book,
      testChapter(debts: ['旧账本']), goodDraft(60));
  check('伏笔写了就不报', !withDebt.items.any((i) => i.code == 'debt'));

  final meta = auditDraft(book, testChapter(), '${goodDraft(60)}\n\n以下是本章小结。');
  check('抓得到说明文字混进正文', meta.items.any((i) => i.code == 'meta'));

  // 衔接：正文开头与上一章末尾毫无重叠 → 断片
  final detached = auditDraft(book, testChapter(), goodDraft(60), prevTail: prev);
  check('抓得到没接上上一章', detached.items.any((i) => i.code == 'continuity'),
      detached.lines.join(' | '));

  final attached = auditDraft(book, testChapter(),
      '海上没有风，灯塔的光扫过水面。\n\n${goodDraft(60)}',
      prevTail: prev);
  check('接上了就不报', !attached.items.any((i) => i.code == 'continuity'),
      attached.lines.join(' | '));
  check('合格的稿子不 blocking', !attached.blocking, attached.lines.join(' | '));

  // ---------------- 结构判据：不拦，只记
  final repeat = auditDraft(book, testChapter(),
      '他把杯子放下。\n\n' * 20);
  check('抓得到复读', repeat.items.any((i) => i.code == 'repeat'));
  check('复读不 blocking（只记）',
      !repeat.items.where((i) => i.code == 'repeat').any((i) => i.level == 'hard'));

  // ---------------- 偏好判定解析
  eq('通过 → 空', parsePrefsVerdict('通过').length, 0);
  eq('违反行 → 一条',
      parsePrefsVerdict('违反：不写内心独白 | 她心里想着，觉得很难过').length, 1);
  eq('空输出不算违反', parsePrefsVerdict('').length, 0);

  // ---------------- 任务树
  final tmp = Directory.systemTemp.createTempSync('snevol-task-');
  final root = tmp.path.replaceAll('\\', '/');
  final store = ProjectStoreV2(root);
  final b = store.create('任务测试');
  final tasks = TaskStore(root);

  final t = tasks.create(b.id, goal: '写一本关于旧宅的小说', chapters: 2);
  eq('节点数 = 3 + 章节数', t.nodes.length, 5);
  eq('任务 id', t.id, 't001');
  eq('初始进度为 0', t.progress, 0.0);
  check('没有残留的 .tmp 文件',
      !Directory(tasks.dirOf(b.id)).listSync().any((e) => e.path.endsWith('.tmp')));

  final back = tasks.get(b.id, t.id);
  check('读得回来', back != null);
  eq('goal 原样保留', back!.goal, '写一本关于旧宅的小说');
  eq('续跑从第一个节点开始', back.nextNode()!.id, 'n1');

  back.nodes.first.phase = 'done';
  back.nodes.first.result = '前提写好了';
  tasks.save(back);
  final again = tasks.get(b.id, t.id)!;
  eq('已完成的不会重跑', again.nextNode()!.id, 'n2');
  eq('产物摘要也留下了', again.nodes.first.result, '前提写好了');
  eq('进度跟着变', again.progress, 0.2);

  again.nodes[1].phase = 'failed';
  tasks.save(again);
  final third = tasks.get(b.id, t.id)!;
  eq('失败节点不挡后面的', third.nextNode()!.id, 'n3');

  final t2 = tasks.create(b.id, goal: '第二本', chapters: 1);
  eq('第二个任务编号递增', t2.id, 't002');
  eq('列表按时间倒序', tasks.list(b.id).first.id, 't002');

  final tooMany = tasks.create(b.id, goal: '太多章', chapters: 99);
  eq('章节数被夹住', tooMany.nodes.length, 3 + TaskStore.maxChapters);

  tmp.deleteSync(recursive: true);

  if (_fails.isEmpty) {
    stdout.writeln('自检 + 任务树 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
