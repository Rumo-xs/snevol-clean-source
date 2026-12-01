// 自检：不依赖 package:test（本包刻意零依赖），跑 `dart run bin/selftest.dart`。
//
// 验的是「两个实现等价」这件事本身：
//   1. 编码用例的期望值由 Python 版 textio.decode_bytes 生成（tools/gen_text_fixtures.py），
//      Dart 这边逐条对上才算过；
//   2. slugify / validPid / nextId 是数据兼容面，规则错一个字，同一本书就会落到
//      不同的目录名上 —— 所以这些也按 Python 的行为逐条钉死。
import 'dart:convert';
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

void expectNoMore(Object? _) {}

void eq(String name, Object? got, Object? want) {
  check(name, got == want, 'got=${_show(got)} want=${_show(want)}');
}

String _show(Object? v) {
  final s = '$v';
  return s.length <= 60 ? s : '${s.substring(0, 60)}…';
}

Future<void> main() async {
  final fixtures = File('test/fixtures/text_encodings.json');
  if (!fixtures.existsSync()) {
    stderr.writeln('缺少用例文件，先跑：python tools/gen_text_fixtures.py');
    exit(2);
  }
  final doc = jsonDecode(fixtures.readAsStringSync()) as Map<String, dynamic>;
  final cases = (doc['cases'] as List).cast<Map<String, dynamic>>();

  // ---- 1. 编码：与 Python 逐条对齐
  for (final c in cases) {
    final name = c['name'] as String;
    final raw = base64.decode(c['bytes_b64'] as String);
    final got = decodeBytes(raw);
    eq('decode/$name', got.text, c['expect_text']);
  }

  // BOM 不该留在正文里（否则 JSON 解析、字数统计全会被一个不可见字符带偏）
  final withBom = decodeBytes(<int>[0xEF, 0xBB, 0xBF, 0x41]);
  eq('bom/剥离', withBom.text, 'A');
  check('bom/不产生替换符', !hasReplacement(withBom.text));

  // GBK 读出来的应该是正常中文，不是一排问号或替换符
  final gbk = decodeBytes(utf8.encode('x') + [0xB9, 0xE9, 0xD0, 0xE6]) // "归墟"
      .text;
  eq('gbk/中文', gbk, 'x归墟');

  // 二进制判定：前 4KB 出现 NUL
  check('binary/有 NUL', looksBinary(<int>[1, 2, 0, 3]));
  check('binary/纯文本', !looksBinary(utf8.encode('第一章 起点')));

  // ---- 2. 目录名与 id
  eq('slugify/普通', slugify('归墟'), '归墟');
  eq('slugify/去非法字符', slugify('书:名/测试?'), '书名测试');
  eq('slugify/空白折叠', slugify('  多   空格  '), '多 空格');
  eq('slugify/尾点去掉', slugify('地狱..'), '地狱');
  eq('slugify/空→未命名', slugify('   '), '未命名');
  eq('slugify/超长截断', slugify('书' * 80).length, 60);

  check('validPid/正常', validPid('归墟'));
  check('validPid/空', !validPid(''));
  check('validPid/点', !validPid('.'));
  check('validPid/点点', !validPid('..'));
  check('validPid/尾点', !validPid('书名.'));
  check('validPid/前后空格', !validPid(' 书名'));
  check('validPid/非法字符', !validPid('书:名'));
  check('validPid/保留名', !validPid('CON'));
  check('validPid/保留名小写', !validPid('con'));
  check('validPid/超长', !validPid('书' * 81));

  // nextId：删过一条之后不能撞号（这是 Python 版踩过的真 bug）
  eq('nextId/空列表', nextId(const <String>[], 'c'), 'c1');
  eq('nextId/顺延', nextId(const ['c1', 'c2'], 'c'), 'c3');
  eq('nextId/中间缺号', nextId(const ['c1', 'c3'], 'c'), 'c2');
  eq('nextId/补零', nextId(const ['d001', 'd002'], 'd', width: 3), 'd003');
  eq('nextId/忽略别的前缀', nextId(const ['x1', 'x2'], 'c'), 'c1');

  // ---- 3. 资源解析：两个实现必须读同一份 prompts / providers
  // （开发期指向 <repo>/engine，打包后靠 SNEVOL_ASSETS_DIR）
  check('paths/prompts 存在', Directory(Paths.promptsDir).existsSync(),
      Paths.promptsDir);
  check('paths/providers 存在', Directory(Paths.providersDir).existsSync(),
      Paths.providersDir);
  check('paths/厂商声明可读',
      File(joinPath([Paths.providersDir, 'jethub.json'])).existsSync());

  // ---- 4. 存储：建书 / 章节 / 快照 / 删章级联 / 原子写
  final tmp = Directory.systemTemp.createTempSync('snevol-store-');
  try {
    final store = ProjectStore(tmp.path);

    final p = store.create('归墟', premise: '一个人回到旧宅。', genre: '悬疑');
    eq('store/书名即目录名', p.id, '归墟');
    eq('store/首卷自动建', p.volumes.single.title, '第一卷');
    check('store/project.json 落盘',
        File(joinPath([tmp.path, p.id, 'project.json'])).existsSync());
    check('store/留了 .bak',
        File(joinPath([tmp.path, p.id, backupName])).existsSync());

    // 同名书要顺延成 -2，不能覆盖
    final p2 = store.create('归墟');
    eq('store/同名顺延', p2.id, '归墟-2');

    final ch1 = store.addChapter(p.id, '第一章 起点');
    eq('store/首章 id', ch1.id, 'ch001');
    final ch2 = store.addChapter(p.id, '第二章 门后');
    eq('store/次章 id', ch2.id, 'ch002');
    var dup = false;
    try {
      store.addChapter(p.id, '第二章 门后');
    } on ArgumentError {
      dup = true;
    }
    check('store/同名章节拒绝', dup);

    store.writeChapter(p.id, ch1.id, '他推开门，屋里没有人。');
    eq('store/正文往返', store.readChapter(p.id, ch1.id), '他推开门，屋里没有人。');
    final reread = store.get(p.id)!.chapter(ch1.id)!;
    eq('store/字数按非空白算', reread.words, 11);
    eq('store/指纹长度', reread.contentHash.length, 16);
    eq('store/指纹稳定', reread.contentHash, contentHash('他推开门，屋里没有人。'));
    check('store/指纹忽略空白', contentHash('他 推开\n门') == contentHash('他推开门'));

    // 快照：改内容才留，且最多 12 份
    store.writeChapter(p.id, ch1.id, '第二版正文，改了。');
    eq('store/改动后留快照', store.listSnapshots(p.id, ch1.id).length, 1);
    for (var i = 3; i < 18; i++) {
      store.writeChapter(p.id, ch1.id, '第 $i 版，内容不同。');
    }
    final snaps = store.listSnapshots(p.id, ch1.id);
    check('store/快照不超过上限', snaps.length <= maxSnapshots, '${snaps.length}');
    check('store/快照时间戳唯一',
        snaps.map((s) => s['stamp']).toSet().length == snaps.length);

    // 回滚
    final stamp = snaps.first['stamp'] as String;
    check('store/回滚成功', store.restore(p.id, ch1.id, stamp));
    var badStamp = false;
    try {
      store.restore(p.id, ch1.id, '../escape');
    } on ArgumentError {
      badStamp = true;
    }
    check('store/非法快照标识被拒', badStamp);

    // 删章要连带清掉记忆与快照
    final project = store.get(p.id)!;
    project.facts.add(Fact(key: 'x', value: 'y', chapter: ch2.id));
    project.states.add(CharState(character: '沈砚', chapter: ch2.id));
    project.factsTried.add(ch2.id);
    store.save(project);
    check('store/删章返回真', store.deleteChapter(p.id, ch2.id));
    final after = store.get(p.id)!;
    eq('store/章节已摘除', after.chapters.length, 1);
    eq('store/事实已清', after.facts.length, 0);
    eq('store/状态已清', after.states.length, 0);
    eq('store/抽取记录已清', after.factsTried.length, 0);
    check('store/正文已删',
        !File(joinPath([tmp.path, p.id, 'chapters', '${ch2.id}.md'])).existsSync());
    eq('store/快照目录已清', store.listSnapshots(p.id, ch2.id).length, 0);

    // 非法 pid 一律当「不存在」，不许抛到上层变成 500
    eq('store/穿越 pid 读不到', store.get('../etc'), null);
    eq('store/保留名读不到', store.get('CON'), null);

    // 列表按 updated 倒序
    final list = store.listProjects();
    eq('store/列表数量', list.length, 2);
    eq('store/列表最新在前', list.first.id, p.id);

    // 正文超过 8MB 要拒（不是静默截断）
    var tooBig = false;
    try {
      store.writeChapter(p.id, ch1.id, 'x' * (maxChapterBytes + 1));
    } on ArgumentError {
      tooBig = true;
    }
    check('store/超限正文被拒', tooBig);

    // 写不存在章节：必须先报错，且不能留下孤儿 md
    var missing = false;
    try {
      store.writeChapter(p.id, 'ch099', '不该留下');
    } on StateError {
      missing = true;
    }
    check('store/写不存在章节报错', missing);
    check('store/不产生孤儿 md',
        !File(joinPath([tmp.path, p.id, 'chapters', 'ch099.md'])).existsSync());
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上偶尔删不掉，交给系统清临时目录
    }
  }

  // ---- 5. v2 存储：拆文件 + 追加日志 + 迁移
  final tmp2 = Directory.systemTemp.createTempSync('snevol-v2-');
  try {
    final v1 = ProjectStore(tmp2.path);
    final v2 = ProjectStoreV2(tmp2.path);

    // 先用 v1 建一本"有历史"的书（含事实/状态/会话），再迁移
    final old = v1.create('归墟', premise: '一个人回到旧宅。');
    final oldCh = v1.addChapter(old.id, '第一章 起点');
    v1.writeChapter(old.id, oldCh.id, '他推开门，屋里没有人。');
    v1.setSummary(old.id, oldCh.id, '他进了门');
    final oldBook = v1.get(old.id)!;
    oldBook.facts.add(Fact(key: '沈砚.疤', value: '九针', chapter: oldCh.id));
    oldBook.states.add(CharState(character: '沈砚', chapter: oldCh.id, condition: '在旧宅'));
    v1.save(oldBook);
    Directory(joinPath([tmp2.path, old.id, 'chat'])).createSync(recursive: true);
    File(joinPath([tmp2.path, old.id, 'chat', 'session.json'])).writeAsStringSync(
        '{"version":1,"turns":[{"id":"t1","instruction":"写一段","answer":"好"}]}');

    final migrated = v2.migrateFromV1(v1);
    eq('v2/迁移本数', migrated, 1);
    check('v2/生成 book.json',
        File(joinPath([tmp2.path, old.id, 'book.json'])).existsSync());
    check('v2/旧 project.json 留档',
        File(joinPath([tmp2.path, old.id, 'project.json.v1.bak'])).existsSync());
    check('v2/事实日志',
        File(joinPath([tmp2.path, old.id, 'memory', 'facts.jsonl'])).existsSync());
    check('v2/会话日志',
        File(joinPath([tmp2.path, old.id, 'chat', 'turns.jsonl'])).existsSync());

    final after = v2.get(old.id)!;
    eq('v2/正文保留', v2.readChapter(old.id, oldCh.id), '他推开门，屋里没有人。');
    eq('v2/章节摘要保留', after.chapter(oldCh.id)!.summary, '他进了门');
    eq('v2/事实保留', after.facts.single.value, '九针');
    eq('v2/状态保留', after.states.single.condition, '在旧宅');
    eq('v2/迁移幂等', v2.migrateFromV1(v1), 0);

    // 懒升级：没有 book.json 的老书，第一次读就该自动转 v2，且内容不丢
    final lazy = v1.create('懒升级', premise: '还没迁移');
    final lazyCh = v1.addChapter(lazy.id, '第一章');
    v1.writeChapter(lazy.id, lazyCh.id, '老的正文。');
    final lazyBook = v1.get(lazy.id)!;
    lazyBook.facts.add(Fact(key: 'k', value: 'v', chapter: lazyCh.id));
    v1.save(lazyBook);
    final upgraded = v2.get(lazy.id)!;
    eq('v2/懒升级读到正文', v2.readChapter(lazy.id, lazyCh.id), '老的正文。');
    eq('v2/懒升级保留事实', upgraded.facts.single.key, 'k');
    check('v2/懒升级写了 book.json',
        File(joinPath([tmp2.path, lazy.id, 'book.json'])).existsSync());

    // 列表必须认得只有 project.json 的老书：否则 v2 一上线，
    // 用户之前的书在界面上整批消失（懒升级永远轮不到）
    final v1Only = v1.create('只有v1', premise: '还没升级');
    final listed = v2.listProjects().map((p) => p.id).toList();
    check('v2/列表包含 v1 老书', listed.contains(v1Only.id), '$listed');

    // save 绝不能把事实/状态写回 book.json（否则又变回单体文件）
    final book = File(joinPath([tmp2.path, old.id, 'book.json'])).readAsStringSync();
    check('v2/book.json 不含 facts', !book.contains('"facts"'));
    check('v2/book.json 不含 states', !book.contains('"states"'));
    check('v2/book.json 带版本号', book.contains('"version": 2'));

    // 关键回归：追加事实后 save 一次，事实不能丢
    v2.appendFacts(old.id, [
      Fact(key: '陈屿.身份', value: '建筑师', chapter: oldCh.id),
    ]);
    final p2 = v2.get(old.id)!;
    p2.title = '归墟（改名）';
    v2.save(p2);
    final p3 = v2.get(old.id)!;
    eq('v2/save 后事实不丢', p3.facts.length, 2);
    eq('v2/save 生效', p3.title, '归墟（改名）');

    // 删章要把它的事实从日志里清掉（v1 那套在 v2 里会留幽灵记忆）
    final ch2 = v2.addChapter(old.id, '第二章 门后');
    v2.appendStates(old.id, [CharState(character: '沈砚', chapter: ch2.id)]);
    v2.deleteChapter(old.id, ch2.id);
    final p4 = v2.get(old.id)!;
    eq('v2/删章清日志', p4.states.where((s) => s.chapter == ch2.id).length, 0);

    // 日志膨胀要 compaction：同一个 key 反复写，行数不该无限涨
    final bulk = <Fact>[];
    for (var i = 0; i < 500; i++) {
      bulk.add(Fact(key: '同一个.键', value: '第 $i 版', chapter: 'ch009'));
    }
    v2.appendFacts(old.id, bulk);
    final logLines = File(joinPath([tmp2.path, old.id, 'memory', 'facts.jsonl']))
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .length;
    check('v2/日志已压缩', logLines < 400, '$logLines 行');
    final compacted = v2.get(old.id)!;
    final same = compacted.facts.where((f) => f.key == '同一个.键').toList();
    eq('v2/压缩后保留最后一条', same.length, 1);
    eq('v2/压缩后值正确', same.single.value, '第 499 版');
  } finally {
    try {
      tmp2.deleteSync(recursive: true);
    } on FileSystemException {
      // 同上
    }
  }


  // ---- 6. 运行时：去重 / 优先级 / 截止 / 取消 / 记账
  final order = <String>[];
  final jobs = JobQueue(concurrency: 1);

  // 同 key 连入三次：只有最后一份该真正跑完（前两份被取消）
  for (var i = 0; i < 3; i++) {
    jobs.enqueue('absorb:ch1', 'absorb', (token) async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      token.throwIfCancelled();
      order.add('absorb-$i');
    });
  }
  await jobs.drain();
  eq('runtime/同 key 只跑最后一份', order.where((x) => x.startsWith('absorb')).join(','),
      'absorb-2');

  // 优先级：user 要排在同批 background 前面
  order.clear();
  jobs.enqueue('slow', 'seed', (token) async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }, priority: JobPriority.user);
  jobs.enqueue('bg', 'housekeeping', (token) async {
    order.add('bg');
  });
  jobs.enqueue('user', 'user', (token) async {
    order.add('user');
  }, priority: JobPriority.user);
  await jobs.drain();
  eq('runtime/用户任务优先', order.join(','), 'user,bg');

  // 截止时间：跑得比 deadline 久 → timedOut（而不是 failed）
  final slowJob = jobs.enqueue('deadline', 'x', (token) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    token.throwIfCancelled();
  }, deadline: const Duration(milliseconds: 40));
  check('runtime/入队状态', slowJob.state == JobState.running || slowJob.state == JobState.queued);
  await jobs.drain();
  eq('runtime/超时判定', jobs.lastOf('deadline')!.state, JobState.timedOut);

  // 外部取消：UI 点「停止」
  final cancelJob = jobs.enqueue('cancelme', 'x', (token) async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    token.throwIfCancelled();
  }, priority: JobPriority.user);
  await Future<void>.delayed(const Duration(milliseconds: 10));
  check('runtime/取消返回真', jobs.cancel('cancelme'));
  await jobs.drain();
  eq('runtime/取消状态', jobs.lastOf('cancelme')!.state, JobState.cancelled);
  check('runtime/取消原因留痕', jobs.lastOf('cancelme')!.error.contains('取消'),
      jobs.lastOf('cancelme')!.error);
  expectNoMore(cancelJob);

  // 记账：一行一次调用，按书过滤，汇总数字对得上
  final usageFile = joinPath([tmp2.path, 'usage.jsonl']);
  final usage = UsageLog(usageFile);
  usage.append(const CallRecord(bookId: 'A', purpose: 'agent', provider: 'jethub',
      model: 'buddy/x', ms: 1200, inputTokens: 1000, outputTokens: 200, cachedTokens: 800));
  usage.append(const CallRecord(bookId: 'A', purpose: 'facts', provider: 'jethub',
      model: 'buddy/x', ms: 400, inputTokens: 500, outputTokens: 50, creditsUsed: 2.5));
  usage.append(const CallRecord(bookId: 'B', purpose: 'review', provider: 'jethub',
      model: 'trae/y', ms: 300, inputTokens: 10, outputTokens: 5, ok: false, error: 'boom'));
  eq('runtime/账本条数', usage.all().length, 3);
  eq('runtime/按书过滤', usage.all(bookId: 'A').length, 2);
  final sum = usage.summary(bookId: 'A');
  eq('runtime/汇总入', sum['input_tokens'], 1500);
  eq('runtime/汇总出', sum['output_tokens'], 250);
  eq('runtime/汇总积分', sum['credits_used'], 2.5);
  eq('runtime/失败计数', usage.summary()['failed'], 1);


  // ---- 7. 知识库：分块 / 中文 BM25 / always 注入 / 删除
  final kbDir = Directory.systemTemp.createTempSync('snevol-kb-');
  try {
    final kbStore = ProjectStoreV2(kbDir.path);
    final kbBook = kbStore.create('知识库测试');
    final kb = KnowledgeBase(kbStore);

    final k1 = kb.addDoc(kbBook.id,
        title: '人物设定',
        text: '# 沈砚\n沉默记仇，手腕上有一道旧疤。\n\n# 陈屿\n建筑师，喜欢雨夜。',
        always: true);
    final k2 = kb.addDoc(kbBook.id,
        title: '地点',
        text: '# 归墟\n旧宅在城西，门口有棵石榴树。');
    eq('kb/文档数', kb.listDocs(kbBook.id).length, 2);
    eq('kb/文档 id 顺延', k2, 'k002');
    eq('kb/always 标记', kb.alwaysDocs(kbBook.id).single.id, k1);
    check('kb/正文字数统计', kb.listDocs(kbBook.id).first.chars > 0);

    final hitScar = kb.search(kbBook.id, '手腕上的疤');
    check('kb/能搜到疤', hitScar.isNotEmpty && hitScar.first.docId == k1,
        '${hitScar.map((h) => h.docId).toList()}');
    final hitPlace = kb.search(kbBook.id, '石榴树');
    check('kb/能搜到地点', hitPlace.isNotEmpty && hitPlace.first.docId == k2);
    check('kb/结果带出处', hitPlace.first.label.contains('归墟'), hitPlace.first.label);

    // 只出现在一篇里：排第一的必须是它（不是随机）
    eq('kb/排序命中', kb.search(kbBook.id, '建筑师').first.docId, k1);
    // 完全不相关的词不该乱命中
    eq('kb/无关词不返回', kb.search(kbBook.id, '量子力学').length, 0);

    // 超长文本要切多块
    final long = List.generate(30, (i) => '第 $i 段。' * 20).join('\n\n');
    final k3 = kb.addDoc(kbBook.id, title: '长资料', text: long);
    check('kb/长文被切块', kb.listDocs(kbBook.id).last.chunks > 1,
        '${kb.listDocs(kbBook.id).last.chunks}');

    check('kb/删除成功', kb.removeDoc(kbBook.id, k3));
    eq('kb/删除后文档数', kb.listDocs(kbBook.id).length, 2);
    eq('kb/删除后搜不到', kb.search(kbBook.id, '第 7 段').length, 0);

    // 分词：中文按 bigram，英文按整词
    final toks = tokenize('归墟 Rainy 夜');
    check('kb/中文 bigram', toks.contains('归墟'), '$toks');
    check('kb/英文整词', toks.contains('rainy'), '$toks');
  } finally {
    try {
      kbDir.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  // ---- 结果
  final total = _pass + _fails.length;
  if (_fails.isEmpty) {
    stdout.writeln('全部通过：$total 项');
    exit(0);
  }
  stdout.writeln('通过 $_pass / $total，失败 ${_fails.length}：');
  for (final f in _fails) {
    stdout.writeln('  ✗ $f');
  }
  exit(1);
}
