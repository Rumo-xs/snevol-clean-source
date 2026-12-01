// 改写链路的硬约束验收。跑 `dart run bin/writeflow_test.dart`。
//
// 钉的是 2026-11-14 那次「只改少量内容却烧了 93 万 token」暴露出来的五处缺陷。
// 每一条都对应一个真实观测数字，改坏了就会退回到那个数字：
//
//   1. read_chapter 被腰斩 → 模型认定「章节坏了」→ 整章重写
//   2. 没有 patch → 改一句台词也得整章重发（4000–7700 字输出）
//   3. replace 无护栏 → 4643 字的章被 1054 字覆盖，越补越短
//   4. 每次写入都清空摘要 → 摘要要重花一次 LLM 调用重算
//   5. 写一次必读一次 → 21 次写配 60 次读，读回传 15.7 万字
//   6. 同一章读 19 次全留在上下文（ch043 累计 5.1 万字）
//   7. 委派分支吞掉 patch / 吞掉主模型写的正文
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

void eq(String name, Object? got, Object? want) {
  check(name, got == want, 'got=${_show(got)} want=${_show(want)}');
}

/// 列表比较。`eq` 用的是 `==`，两个内容相同的 List 在 Dart 里并不相等。
void eqList(String name, List<String> got, List<String> want) {
  var ok = got.length == want.length;
  for (var i = 0; ok && i < got.length; i++) {
    if (got[i] != want[i]) ok = false;
  }
  check(name, ok, 'got=$got want=$want');
}

String _show(Object? v) {
  final s = '$v';
  return s.length <= 80 ? s.replaceAll('\n', '⏎') : '${s.substring(0, 80)}…';
}

/// 造一章有辨识度的正文：每段都带段号，方便断言「这章没被别的章覆盖」。
String chapterText(int n, {int paras = 60}) {
  final sb = StringBuffer();
  for (var i = 0; i < paras; i++) {
    sb.writeln('第${i + 1}段：他把窗推开，雨声一下子涌进来，'
        '桌面上的纸被风掀起一角，露出底下压着的旧照片。');
  }
  return '${sb.toString().trim()}（本章第 $n 号，用于定位）';
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-writeflow-');
  final store = ProjectStoreV2(tmp.path);
  try {
    await _run(store);
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  }

  stdout.writeln('通过 $_pass 例');
  if (_fails.isNotEmpty) {
    stdout.writeln('失败 ${_fails.length} 例：');
    for (final f in _fails) {
      stdout.writeln('  ✗ $f');
    }
    exit(1);
  }
  stdout.writeln('全部通过');
}

Future<void> _run(ProjectStoreV2 store) async {
  final tools = Tools(store);
  final book = store.create('验收书', premise: '一个人回到旧宅。');
  final pid = book.id;
  final ch1 = store.addChapter(pid, '第一章 雨夜');
  final ch2 = store.addChapter(pid, '第二章 门后');
  // ch1 刻意超过 maxReadChars(3600)：要验「一次读不完会不会明确告知」
  final full = chapterText(1, paras: 120);
  store.writeChapter(pid, ch1.id, full);
  store.writeChapter(pid, ch2.id, chapterText(2, paras: 40));
  check('fixture/ch1 足够长', full.length > 4000, '${full.length} 字');

  // ── 1. read_chapter：不腰斩、写清范围、留续读入口 ──
  //
  // 故障原形：maxReadChars(6000) > maxToolChars(4000)，章节被切在第 4000 字，
  // 恰好切掉「还有 N 字，用 offset 继续」那行，模型看到「断在半句话上」。
  final r0 = await tools.execute(pid, 'read_chapter', {'chapter_id': ch1.id});
  check('read/不超单次回传上限', r0.length <= 4000, 'len=${r0.length}');
  check('read/写明全章字数', r0.contains('全章 ${full.length} 字'), r0.split('\n').first);
  check('read/写明本次范围', r0.contains('本次显示第 0–'), r0.split('\n').first);
  check('read/尾部给出续读 offset', r0.contains('可用 offset='), r0.substring(r0.length - 60));

  // 用 offset 续读到尾巴，两段拼起来必须覆盖全文（证明切点无重叠无空洞）
  final off = int.parse(RegExp(r'offset=(\d+)').firstMatch(r0)!.group(1)!);
  final r1 = await tools.execute(pid, 'read_chapter', {
    'chapter_id': ch1.id,
    'offset': '$off',
  });
  check('read/续读后没有「还有」了', !r1.contains('可用 offset='), r1.substring(r1.length - 60));
  final body0 = r0.split('\n\n').skip(1).join('\n\n').split('\n…（还有').first;
  final body1 = r1.split('\n\n').skip(1).join('\n\n');
  eq('read/两段拼接等于全文', (body0 + body1).length, full.length);

  // ── 2. patch：改一句就只发一句 ──
  final before = full.length;
  final p1 = await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch1.id,
    'mode': 'patch',
    'old': '第37段：他把窗推开',
    'new': '第37段：他把窗推开一点点',
  });
  final after1 = store.readChapter(pid, ch1.id);
  check('patch/替换生效', after1.contains('第37段：他把窗推开一点点'), p1);
  check('patch/原文已被换掉', !after1.contains('第37段：他把窗推开\n'));
  eq('patch/其余正文一字未动',
      after1.length, before + '第37段：他把窗推开一点点'.length - '第37段：他把窗推开'.length);
  check('patch/回执带字数变化', p1.contains('字 →'), p1);
  check('patch/回执带改动处上下文', p1.contains('改动处：'), p1);

  // patch 找不到原文：必须拒绝，且不能把章写坏
  final p2 = await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch1.id,
    'mode': 'patch',
    'old': '这句话原文里根本没有',
    'new': 'x',
  });
  check('patch/找不到 old 就拒绝', p2.startsWith('错误：原文里找不到'), p2);
  eq('patch/拒绝后正文不变', store.readChapter(pid, ch1.id), after1);

  // patch 歧义：片段出现多次必须拒绝，否则会改错位置
  final p3 = await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch1.id,
    'mode': 'patch',
    'old': '他把窗推开',
    'new': 'x',
  });
  check('patch/片段不唯一就拒绝', p3.startsWith('错误：old 片段在原文里出现多次'), p3);
  eq('patch/唯一性拒绝后正文不变', store.readChapter(pid, ch1.id), after1);

  // ── 3. replace 护栏：不许把长章覆盖成一小段 ──
  final guard = await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch1.id,
    'mode': 'replace',
    'content': '很短的一段。',
  });
  check('replace/短覆盖被拒', guard.startsWith('拒绝写入：'), guard);
  eq('replace/被拒后正文不变', store.readChapter(pid, ch1.id), after1);

  // 写全了就放行（必须超过原章 60%，否则又是上面那道护栏）
  final rewritten = chapterText(11, paras: 130);
  final okReplace = await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch1.id,
    'mode': 'replace',
    'content': rewritten,
  });
  check('replace/足量放行', okReplace.startsWith('已写入'), okReplace);
  eq('replace/放行后内容正确', store.readChapter(pid, ch1.id), rewritten);

  // ── 4. 回执带首尾摘录：省掉「写一次必读一次」 ──
  check('receipt/带开头摘录', okReplace.contains('开头：'), okReplace);
  check('receipt/带结尾摘录', okReplace.contains('结尾：'), okReplace);
  check('receipt/带全章字数', okReplace.contains('全章现有'), okReplace);

  // ── 5. 摘要只在字数剧变（>25%）时作废 ──
  //
  // 原来每次写入都无条件清空 —— 改一句台词，整章摘要就没了，
  // 下一轮要重花一次 LLM 调用重算。这里钉住「小改不动、大改才动」。
  store.setSummary(pid, ch2.id, '这是原文摘要，改一句台词不该让它消失');
  await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch2.id,
    'mode': 'patch',
    'old': '第3段：他把窗推开',
    'new': '第3段：他把窗推开了一点点',
  });
  check('summary/小改动保留摘要',
      store.get(pid)!.chapter(ch2.id)!.summary.contains('不该让它消失'),
      store.get(pid)!.chapter(ch2.id)!.summary);

  // 缩到原长的 70%：过了 replace 护栏（>60%），但超过 25% 阈值 → 作废
  final ch2Len = store.readChapter(pid, ch2.id).length;
  final shrunk = '改' * (ch2Len * 7 ~/ 10);
  await tools.execute(pid, 'write_chapter', {
    'chapter_id': ch2.id,
    'mode': 'replace',
    'content': shrunk,
  });
  check('summary/大改动作废摘要',
      store.get(pid)!.chapter(ch2.id)!.summary.isEmpty,
      store.get(pid)!.chapter(ch2.id)!.summary);

  // ── 6. read_knowledge：切片 + 报剩余（原来 4000 处硬切，只说一个「…」） ──
  final kb = KnowledgeBase(store, actor: 'agent');
  final kid = kb.addDoc(pid, title: '设定集', text: chapterText(21, paras: 120));
  final kLong = await tools.execute(pid, 'read_knowledge', {'id': kid});
  check('knowledge/写明全文长度', kLong.contains('（全文 '), kLong.split('\n').first);
  check('knowledge/给出 offset', kLong.contains('可用 offset='), kLong.substring(kLong.length - 60));
  check('knowledge/不超回传上限', kLong.length <= 4000, 'len=${kLong.length}');

  // ── 7. 委派分流：patch 不委派、append 直落库、整章 replace 拦下 ──
  eq('delegate/patch 不委派',
      shouldDelegateWrite({'mode': 'patch', 'content': '改一句'}), false);
  eq('delegate/append 直落库',
      shouldDelegateWrite({'mode': 'append', 'content': '写一段'}), false);
  eq('delegate/replace+长正文也不委派（要让它落到拦截分支）',
      shouldDelegateWrite({'mode': 'replace', 'content': '字' * 1200}), false);
  eq('delegate/只给 brief 才委派', shouldDelegateWrite({'brief': '写一段'}), true);
  eq('delegate/没内容不委派', shouldDelegateWrite({}), false);

  check('waste/整章 replace 被拦',
      writeReplaceWaste({'mode': 'replace', 'content': '字' * 1200}) != null);
  check('waste/局部 replace 放行',
      writeReplaceWaste({'mode': 'replace', 'content': '字' * 100}) == null);
  check('waste/append 不拦',
      writeReplaceWaste({'mode': 'append', 'content': '字' * 1200}) == null);

  // ── 8. 上下文治理：同参数只留最后一次 ──
  final msgs = <Map<String, Object?>>[];
  Map<String, Object?> call(String id, String name, String argsJson) => {
        'id': id,
        'type': 'function',
        'function': {'name': name, 'arguments': argsJson},
      };
  // 模拟「同一章读 4 次」（offset 不同 → 不能合并）
  for (var i = 0; i < 4; i++) {
    final id = 'r$i';
    msgs.add({
      'role': 'assistant',
      'content': '',
      'tool_calls': [call(id, 'read_chapter', '{"chapter_id":"ch043","offset":${(i + 1) * 10}}')],
    });
    msgs.add({'role': 'tool', 'tool_call_id': id, 'content': '正文第$i片'});
  }
  // 模拟「完全相同的参数读 3 次」（同一 offset → 只留最后一次）
  for (var i = 0; i < 3; i++) {
    final id = 'd$i';
    msgs.add({
      'role': 'assistant',
      'content': '',
      'tool_calls': [call(id, 'read_chapter', '{"chapter_id":"ch043","offset":90}')],
    });
    msgs.add({'role': 'tool', 'tool_call_id': id, 'content': '重复读第$i次'});
  }
  foldOldToolResults(msgs, keep: 99);
  final live = [
    for (final m in msgs)
      if (m['role'] == 'tool' && !'${m['content']}'.startsWith('〔已折叠〕')) '${m['content']}'
  ];
  check('fold/不同 offset 不合并', live.contains('正文第0片') && live.contains('正文第3片'), '$live');
  check('fold/同参数只留最后一次', live.contains('重复读第2次') && !live.contains('重复读第0次'), '$live');

  // 键序不同、带空值的同一调用，必须认成同一指纹
  eq('sig/键序不影响指纹',
      callSignature(call('a', 'read_chapter', '{"chapter_id":"ch043","offset":0}')),
      callSignature(call('b', 'read_chapter', '{"offset":0,"chapter_id":"ch043"}')));
  eq('sig/空值不影响指纹',
      callSignature(call('a', 'read_chapter', '{"chapter_id":"ch043","offset":""}')),
      callSignature(call('b', 'read_chapter', '{"chapter_id":"ch043"}')));
  check('sig/不同参数不同指纹',
      callSignature(call('a', 'read_chapter', '{"chapter_id":"ch043"}')) !=
          callSignature(call('b', 'read_chapter', '{"chapter_id":"ch076"}')));

  // 总字数上限：条数不多但单条很大时也要兜住
  final big = <Map<String, Object?>>[];
  for (var i = 0; i < 20; i++) {
    final id = 'b$i';
    big.add({
      'role': 'assistant',
      'content': '',
      'tool_calls': [call(id, 'read_chapter', '{"chapter_id":"ch$i"}')],
    });
    big.add({'role': 'tool', 'tool_call_id': id, 'content': '字' * 3600});
  }
  foldOldToolResults(big, keep: 99, maxTotalChars: 20000);
  var total = 0;
  var stillFull = 0;
  var foldedCount = 0;
  for (final m in big) {
    if (m['role'] != 'tool') continue;
    final c = '${m['content']}';
    total += c.length;
    if (c.startsWith('〔已折叠〕')) {
      foldedCount++;
    } else {
      stillFull++;
    }
  }
  check('fold/确实折掉了旧条目', foldedCount > 0, 'folded=$foldedCount');
  // 热区 6 条无条件保留（每条 3600 字），上限只管更旧的
  check('fold/热区 6 条未被折', stillFull == 6, 'stillFull=$stillFull');
  check('fold/总字数被压到上限内', total <= 20000 + 6 * 3600 + 20 * 40, 'total=$total');

  // ── 10. 任务台账：给运行一个「单元」概念 ──
  //
  // 这一组钉的是**编排**，不是某个函数：原来一条「改 3 章」的指令跑了 67 轮，
  // ch043 一章占 24 轮、整章覆盖 6 次。台账就是不许它无限重掷。
  //
  // 注意 allowWrite / recordWrite 是两件事：前者只判定，后者按「真的落库了」
  // 记账。早先揉成一件时，被护栏挡回去的尝试也占额度，把真正需要的第 3 次封死。
  var lb = RunLedger();
  String? tryWrite(RunLedger l, String cid, String mode, {bool landed = true}) {
    final block = l.allowWrite(cid, mode);
    if (block == null) l.recordWrite(cid, mode, landed: landed);
    return block;
  }

  for (var i = 0; i < 3; i++) {
    eq('ledger/整章覆盖第 ${i + 1} 次放行', tryWrite(lb, 'ch043', 'replace'), null);
  }
  final block4 = lb.allowWrite('ch043', 'replace');
  check('ledger/第 4 次整章覆盖被拦', block4 != null, '$block4');
  check('ledger/拦住时指明改用 patch', block4!.contains('mode=patch'), block4);
  check('ledger/拦住时讲清为什么', block4.contains('判断标准没进上下文'), block4);
  check('ledger/拦住时给「其实已经可以了」这条出口',
      block4.contains('其实已经可以了'), block4);
  eq('ledger/第 4 次尝试不额外计数', lb.overwritesOf('ch043'), 3);

  // 没落库的尝试不占额度 —— 这是 e2e 探针发现的坑
  lb = RunLedger();
  for (var i = 0; i < 5; i++) {
    tryWrite(lb, 'ch050', 'replace', landed: false);
  }
  eq('ledger/被挡回的写不占额度', lb.overwritesOf('ch050'), 0);
  eq('ledger/被挡回的写不算「动过」', lb.touched.contains('ch050'), false);
  for (var i = 0; i < 3; i++) {
    eq('ledger/挡回 5 次后仍可写第 ${i + 1} 次', tryWrite(lb, 'ch050', 'replace'), null);
  }

  lb = RunLedger();
  for (var i = 0; i < 4; i++) {
    eq('ledger/追加第 ${i + 1} 次放行', tryWrite(lb, 'ch076', 'append'), null);
  }
  final blockAppend = lb.allowWrite('ch076', 'append');
  check('ledger/追加第 5 次被拦', blockAppend != null, '$blockAppend');
  check('ledger/追加被拦时问目标长度', blockAppend!.contains('打算写到多少字'), blockAppend);

  lb = RunLedger();
  for (var i = 0; i < 10; i++) {
    eq('ledger/patch 不计上限（第 ${i + 1} 次）', tryWrite(lb, 'ch070', 'patch'), null);
  }
  eq('ledger/patch 记在另一个账上', lb.patchesOf('ch070'), 10);
  eq('ledger/patch 不占覆盖额度', lb.overwritesOf('ch070'), 0);

  // 回执前缀判定：成功只有两种开头
  eq('ledger/已写入算落库', RunLedger.landed('已写入 ch001，本次 900 字'), true);
  eq('ledger/已 patch 算落库', RunLedger.landed('已 patch ch001：12 字 → 13 字'), true);
  eq('ledger/拒绝写入不算落库', RunLedger.landed('拒绝写入：本次 content 只有 7 字'), false);
  eq('ledger/已拦下不算落库', RunLedger.landed('已拦下，**没有写入**。'), false);
  eq('ledger/错误不算落库', RunLedger.landed('错误：找不到章节 ch999'), false);

  // 读：同一区间读过就不再重发正文
  final lb4 = RunLedger(pageChars: 3600);
  eq('ledger/首次读放行', lb4.allowRead('ch043', 0), null);
  final again = lb4.allowRead('ch043', 0);
  check('ledger/同一区间再读被拦', again != null, '$again');
  check('ledger/拦住时说明正文没变', again!.contains('正文没有任何变化'), again);
  eq('ledger/换 offset 放行', lb4.allowRead('ch043', 3600), null);
  eq('ledger/翻页时部分重叠仍放行', lb4.allowRead('ch043', 2000), null);

  // 台账投影：把「已经花了多少」摆到模型眼前
  final lb5 = RunLedger();
  tryWrite(lb5, 'ch043', 'replace');
  tryWrite(lb5, 'ch043', 'replace');
  tryWrite(lb5, 'ch043', 'patch');
  lb5.allowRead('ch043', 0);
  tryWrite(lb5, 'ch070', 'append');
  final board = lb5.describe(step: 12, pending: ['ch076']);
  check('ledger/投影列出每章各做了什么',
      board.contains('ch043') && board.contains('整章覆盖 2') && board.contains('patch 1'),
      board);
  check('ledger/投影标出还没动的章', board.contains('ch076：还没动'), board);
  check('ledger/投影点明还剩几章', board.contains('还剩 1 章'), board);
  check('ledger/投影写明步数', board.contains('第 12 步'), board);
  eq('ledger/没动过任何章时不投影', RunLedger().describe(), '');

  // 连续读：只提醒、不拦截。
  //
  // 实测轮 54–58 连着 read_chapter 四次才动笔、轮 60–61 又连读两次 ——
  // 每一轮都要背一整套上下文，产出的信息是 0。这是编排层最大的一笔浪费
  // （96 次调用里 22 次是重读，占 23%），比整章重掷更常见。
  final lb6 = RunLedger();
  eq('read/读 1 次不提醒', lb6.readNudge, null);
  lb6.allowRead('ch043', 0);
  eq('read/读 1 次后仍不提醒', lb6.readNudge, null);
  lb6.allowRead('ch043', 3600);
  eq('read/读 2 次仍不提醒（翻页是正常的）', lb6.readNudge, null);
  lb6.allowRead('ch043', 7200);
  final nudge3 = lb6.readNudge;
  check('read/连读 3 次开始提醒', nudge3 != null, '$nudge3');
  check('read/提醒点明缺的是决定',
      nudge3 != null && nudge3.contains('缺的不是材料，是决定'), '$nudge3');
  check('read/提醒给出 patch 这条出口',
      nudge3 != null && nudge3.contains('mode=patch'), '$nudge3');
  eq('read/连读计数累计', lb6.readStreak, 3);
  check('read/投影里也写着连读', lb6.describe(step: 5).contains('连着读 3 次'),
      lb6.describe(step: 5));

  // **按读次数硬停已取消**（2026-11-15）：实测 8 次太容易误伤 ——
  // 「读 3 章、每章读 3 遍」是正常核对，也会触顶。
  // 现在只有提示，收束交给模型自己的计划（planDoneButWorking）。
  final lb8 = RunLedger();
  for (var i = 1; i <= 8; i++) {
    lb8.allowRead('ch${i.toString().padLeft(3, '0')}', 0);
  }
  eq('read/通读时计数照样累计', lb8.readStreak, 8);
  eq('read/通读时同一章只读 1 次', lb8.streakHotReads, 1);
  check('read/连读 8 次不再有任何“该停”的判据',
      !lb8.planDoneButWorking, 'plan 为空时不该判空转');
  // 打转且没计划时，唯一出口是催它写计划
  final lbNudge = RunLedger()
    ..readStreak = 4
    ..toolCalls = 4;
  check('read/连读多次会催写计划', lbNudge.planNudge != null, 'planNudge');

  final lb9 = RunLedger();
  for (var i = 0; i < 3; i++) {
    lb9.allowRead('ch043', i * 3600);
  }
  eq('read/同一章三次即算打转', lb9.streakHotReads, 3);
  eq('read/打转时指出是哪一章', lb9.streakHotChapter, 'ch043');
  lb9.recordWrite('ch043', 'patch');
  eq('read/写一次打转计数也清空', lb9.streakHotReads, 0);

  lb6.recordWrite('ch043', 'patch');
  eq('read/写一次即清零', lb6.readStreak, 0);
  eq('read/清零后不再提醒', lb6.readNudge, null);

  // 没落库的写不算「动过笔」：正文一个字都没变，仍是在打转
  final lb7 = RunLedger();
  for (var i = 0; i < 3; i++) {
    lb7.allowRead('ch043', i * 3600);
  }
  eq('read/连读 3 次', lb7.readStreak, 3);
  lb7.recordWrite('ch043', 'replace', landed: false);
  eq('read/没落库的写不清零', lb7.readStreak, 3);

  // ── 11. 工作单：认得出「这次动哪几章」才谈得上逐章收口 ──
  //
  // 67 轮里最致命的一句缺失是「三章里还剩两章没动」。这句话要有主语，
  // 主语只能从指令里认出来 —— 认不出就闭嘴，不猜。
  final chs = [
    Chapter(id: 'ch043', title: '雨夜'),
    Chapter(id: 'ch070', title: '旧账'),
    Chapter(id: 'ch076', title: '顶头上司'),
  ];
  eqList('stages/ch043 形态', chaptersInInstruction(chs, '把 ch043 的结尾改一下'),
      ['ch043']);
  eqList('stages/CH-76 形态', chaptersInInstruction(chs, 'CH-76 那段重写'),
      ['ch076']);
  eqList('stages/第43章 形态', chaptersInInstruction(chs, '第43章里加一段'),
      ['ch043']);
  eqList('stages/第43、70、76章 顿号列表',
      chaptersInInstruction(chs, '第43、70、76章都插入一段亲密戏'),
      ['ch043', 'ch070', 'ch076']);
  eqList('stages/第43-45章 区间只取存在的',
      chaptersInInstruction(chs, '第43-45章统一改口吻'), ['ch043']);
  eqList('stages/顺序按书里排，不按嘴里的顺序',
      chaptersInInstruction(chs, '先改第76章，再改第43章'),
      ['ch043', 'ch076']);
  eqList('stages/认不出就不猜', chaptersInInstruction(chs, '把整体节奏收紧一点'), []);
  eqList('stages/点了不存在的章也不猜',
      chaptersInInstruction(chs, '第99章重写'), []);
  eqList('stages/同一章说两遍只算一次',
      chaptersInInstruction(chs, '第43章和 ch043 都改'), ['ch043']);

  final hint = stageHint(['ch043', 'ch070', 'ch076']);
  check('stages/工作单点明章数', hint.contains('涉及 3 章'), hint);
  check('stages/工作单给出顺序', hint.contains('ch043 → ch070 → ch076'), hint);
  check('stages/工作单要求一章做完再动下一章',
      hint.contains('一章做完再动下一章'), hint);
  check('stages/工作单把 patch 摆在第一位', hint.contains('mode=patch'), hint);
  check('stages/工作单不许反复重写', hint.contains('一章最多重写一次'), hint);
  check('stages/工作单免掉「读回来确认」',
      hint.contains('不用再读回来确认'), hint);
  check('stages/工作单指向 write_chapters',
      hint.contains('write_chapters'), hint);
  eq('stages/认不出章号时不出工作单', stageHint(const []), '');
  // 单章是即时活，不该被工作单稀释
  eq('stages/单章不出工作单', stageHint(['ch043']), '');

  // 两头夹住：工作单管方向，台账管进度。这里验一次串起来的样子。
  final lbStage = RunLedger();
  tryWrite(lbStage, 'ch043', 'replace');
  final mid = lbStage.describe(
      step: 16, pending: [for (final c in ['ch070', 'ch076']) c]);
  check('stages/中途投影点出还剩两章', mid.contains('还剩 2 章'), mid);
  check('stages/中途投影不把已动的章列成待办',
      !mid.contains('ch043：还没动'), mid);

  // ── 9. 批量读：预算不能再大于单次上限（原来默认 30000 = 上限 7.5 倍） ──
  final rb = await tools.execute(pid, 'read_chapters', {'from': '1', 'count': '26'});
  check('read_chapters/不超回传上限', rb.length <= 4000, 'len=${rb.length}');
  check('read_chapters/单章超预算时明确告知没读完',
      rb.contains('本次只列前') && rb.contains('offset='), rb.split('\n').first);
}
