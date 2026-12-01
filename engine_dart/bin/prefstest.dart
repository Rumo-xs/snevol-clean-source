// 偏好账本自检：`dart run bin/prefstest.dart`
//
// 验的不是 CRUD，是「用户说过的话，下一章还算数」这条链路：
//   写入 → 落盘 → 回放 → 按范围过滤 → 进 system → 撤销后不再生效 → 工具层走通。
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
  final tmp = Directory.systemTemp.createTempSync('snevol-prefs-');
  final root = tmp.path.replaceAll('\\', '/');
  const pid = 'b1';
  Directory('$root/$pid').createSync(recursive: true);

  final ledger = PrefsLedger(root);

  // 1 空账本：不能凭空造出一条规矩
  eq('空账本 all 为空', ledger.all(pid).length, 0);
  eq('空账本 rules 为空', ledger.hardRulesFor(pid).length, 0);

  // 2 第一条：id 从 p001 起，措辞能自动判类型
  final p1 = ledger.add(pid, text: '不写内心独白，情绪只给动作', evidence: '第12章');
  eq('id 从 p001 开始', p1?.id, 'p001');
  eq('「不…」判成 ban', p1?.kind, 'ban');
  eq('落盘后读得回', ledger.all(pid).length, 1);

  // 3 第二条：id 递增，措辞判成 require
  final p2 = ledger.add(pid, text: '每章开头先给一个具体物件');
  eq('第二条 id', p2?.id, 'p002');
  eq('「每章」判成 require', p2?.kind, 'require');

  // 4 范围过滤：第 2 卷的规矩不该压到第 1 卷
  final p3 = ledger.add(pid, text: '第二卷多用对话', scope: 'volume:2');
  eq('scope 记账', p3?.scope, 'volume:2');
  eq('第1卷只带全书的', ledger.hardRulesFor(pid, volume: 1).length, 2);
  eq('第2卷带上本卷的', ledger.hardRulesFor(pid, volume: 2).length, 3);

  // 5 taste 只进审阅，不进硬约束
  ledger.add(pid, text: '这种冷一点的调子挺好', kind: 'taste');
  eq('taste 不算硬约束', ledger.hardRulesFor(pid, volume: 2).length, 3);

  // 6 撤销：生效的少一条，记录还在（推翻要留痕）
  check('撤销 p001', ledger.retire(pid, 'p001'));
  eq('撤销后 active 少一条', ledger.active(pid).length, 3);
  eq('撤销后记录仍在',
      ledger.all(pid).where((p) => p.id == 'p001').length, 1);
  check('重复撤销返回 false', !ledger.retire(pid, 'p001'));
  check('撤销不存在返回 false', !ledger.retire(pid, 'p999'));
  eq('撤销后不再注入', ledger.hardRulesFor(pid, volume: 2).length, 2);

  // 7 坏行容错：账本是副产品，一行写坏不能导致打不开书
  File(ledger.pathOf(pid)).writeAsStringSync(
      '这不是 JSON\n{"op":"add","id":"p009"\n',
      mode: FileMode.append);
  eq('坏行不影响读取', ledger.active(pid).length, 3);

  // 8 进 system：规矩要在写之前就在，不是写完再挑错
  final book = Project(id: pid);
  final pack = assemble(book,
      task: 'write',
      instruction: '写第三章',
      hardRules: ledger.hardRulesFor(pid, volume: 1));
  check('system 里有写作规矩', pack.system.contains('【写作规矩】'));
  check('system 里带具体条目', pack.system.contains('必须：每章开头先给一个具体物件'));
  check('已撤销的不再出现', !pack.system.contains('内心独白'));

  final bare = assemble(book, task: 'write', hardRules: const []);
  check('没规矩时不加空段', !bare.system.contains('【写作规矩】'));

  // 9 预算：规矩写太多等于没规矩
  final many = [for (var i = 0; i < 40; i++) '第$i条要求：${'很长' * 30}'];
  final capped = assemble(book, task: 'write', hardRules: many);
  check('600 字预算兜得住', capped.system.length < 900,
      'system=${capped.system.length}');
  check('截断时至少留下几条', capped.system.contains('第0条要求'));

  // 10 工具层：模型实际走的就是这三个
  final store = ProjectStoreV2(root);
  final b = store.create('账本测试');
  final tools = Tools(store, prefs: ledger);
  final r1 = tools.execute(
      b.id, 'remember_preference', {'text': '不要写破折号', 'scope': 'book'});
  check('工具记住一条', r1.startsWith('已记住'), r1);
  final r2 = tools.execute(b.id, 'list_preferences', {});
  check('工具能列出来', r2.contains('不要写破折号'), r2);
  final id3 = ledger.active(b.id).first.id;
  final r3 = tools.execute(b.id, 'forget_preference', {'id': id3});
  check('工具能撤销', r3.startsWith('已撤销'), r3);
  final r4 = tools.execute(b.id, 'forget_preference', {'id': id3});
  check('重复撤销回错误而不是抛异常', r4.startsWith('错误'), r4);

  // 11 工具必须出现在 schemaList 里 —— 否则模型根本看不见，execute 写得再对也没用
  bool hasTool(String name) => tools.schemaList.any((t) {
        final f = t['function'];
        return f is Map && '${f['name']}' == name;
      });
  check('清单里有 remember_preference', hasTool('remember_preference'));
  check('清单里有 forget_preference', hasTool('forget_preference'));
  check('清单里有 list_preferences', hasTool('list_preferences'));

  eq('空文本不落账',
      tools.execute(b.id, 'remember_preference', {'text': '  '}),
      '错误：要记的要求是空的');

  tmp.deleteSync(recursive: true);

  if (_fails.isEmpty) {
    stdout.writeln('偏好账本 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
