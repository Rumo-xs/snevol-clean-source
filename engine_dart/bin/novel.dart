/// 用真模型从零写一部长篇。
///
/// 这不是"测试夹具"，是会真的写到 `project/` 里的东西 —— 所以每一步都能重入：
/// 某章已有合格正文就跳过，中断后重跑不会重写已完成的章。
///
///   dart run bin/novel.dart --to 1           # 先写第一章试水
///   dart run bin/novel.dart                  # 写完剩下的
///   dart run bin/novel.dart --force 2,5      # 指定重写某几章
///
/// 参数：--title / --chapters / --chars / --model / --from / --to / --force /
///       --outline / --reset / --redigest
library;

import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

const _defaultTitle = '退潮';
const _defaultModel = 'jethub/buddy/deepseek-v4.1-flash';
const _defaultChapters = 17;
const _defaultChars = 3000;

/// 设定圣经。
///
/// 第一版我写的是"父亲与潮汐表"，模型把它改写成了"姐姐与沉船"——大纲比我的前提更好，
/// 但第 1 章已经按新设定写完了。**设定一旦落到正文就以正文为准**，所以这里改成
/// 从大纲与第 1 章反推出来的那份，后面 16 章才不会各写各的。
const _premise = '''
一句话：一九九八年一月十七日夜，客货船「海鹭号」在港口外沉没，苏念的姐姐苏晴失踪；六年后，苏念在港务局档案库发现沉船卷宗少了一页。

【时间】现在（二〇〇四年冬）。沉船发生在 1998 年 1 月 17 日夜，海上六级风。
【地点】北方沿海小城埕头：港务局旧楼（地下档案库）、汪洋修船厂、废料场、防波堤、海洋站、航运公司八楼、家属院。
【主角】苏念，二十九岁，港务局档案库档案员。她要弄清姐姐那一夜到底上了哪条船、为什么没回来；她怕自己一直记错了姐姐最后一通电话的时间。
【关键人物】
林素云：苏念的母亲，那晚亲手按掉了女儿的电话，此后每月收到一笔没有寄件人的汇款。
陈默：修船厂焊工，九七年参与给海鹭号加长船体七米，瞒了六年。
周德海：退休港口调度员，沉船那晚在值班室签了字放行。
郑海生：航运公司副总，主导改装与放行，如今管着港务局的上级单位。
老何：档案室老同事，知道卷宗九九年被谁借走过。
老吴：海鹭号生还水手，跳海逃生，腿瘸。
【核心物件】沉船卷宗（载重表缺第 37 页，装订孔还在，纸根被刀片割断）；苏晴的铁盒（蓝头绳、半张潮汐表、刻着 HL-07 的铜牌）；九七年汪洋船厂的加长派工单。
【已知事实】全船十二人，十人获救，苏晴与另一名船员失踪，遗体未找到；官方结论是"那晚风太大"。载重表第 37 页在 1999 年被郑海生借走，没有归还。
【必须贯穿的规矩】镇上所有人一律说"那年风太大"。调查靠档案、口供、实物一层层对上推进，不靠某人突然忏悔；官方介入只发生在最后（省报曝光之后）。
''';

const _style = '''
风格：第三人称限知，全程贴着苏念的感官（咸味、铁锈、湿气、声音）。
冷峻克制，短句为主，对话里不解释情绪，靠动作和停顿交代关系。
不要网络小说腔（不要"嘴角勾起一抹弧度""心脏漏跳一拍"），
不要总结式抒情收尾，不要用"仿佛""宛如"堆比喻。
每一章只推进一到两件事，结尾停在一个具体的动作或发现上。
人物第一次出场用全名（陈默、周德海、郑海生），之后才可以叫"陈师傅""老周"。
''';

Future<void> main(List<String> argv) async {
  final args = _parseArgs(argv);
  final title = args['title'] ?? _defaultTitle;
  final totalChapters = int.tryParse(args['chapters'] ?? '') ?? _defaultChapters;
  final perChapter = int.tryParse(args['chars'] ?? '') ?? _defaultChars;
  final model = args['model'] ?? _defaultModel;
  final from = int.tryParse(args['from'] ?? '') ?? 1;
  final to = int.tryParse(args['to'] ?? '') ?? totalChapters;

  // 真运行态：书库、密钥、用量都落在界面用的那一份，写出来的书直接能在界面打开。
  Paths.homeOverride = r'<APP_ROOT>/.runtime';
  Paths.projectsOverride = r'<APP_ROOT>/project';
  Paths.ensureDirs();

  final registry = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
  )..reload();

  // 网关要宿主在跑；起不来就明确说，而不是让每次调用都 503。
  final hostOk = await JetHubHost.ensure();
  if (!hostOk) {
    stderr.writeln('JetHub 宿主没起来：${JetHubHost.lastNote}');
    exit(2);
  }
  final key = await JetHubHost.syncKey(registry);
  if (key != null) {
    registry.reload();
    print('网关密钥已同步（…${key.substring(key.length - 6)}）');
  }

  final store = ProjectStoreV2(Paths.projects);
  final usage = UsageLog(joinPath([Paths.data, 'usage.jsonl']));
  final llm = LlmClient(registry: registry, usage: usage);

  var book = _openOrCreate(store, title);
  if (book.premise.trim() != _premise.trim()) {
    book.premise = _premise.trim();
    store.save(book);
    book = store.get(book.id) ?? book;
    print('设定已同步（以正文为准的那一版）');
  }
  print('书：${book.title}（${book.id}）· 目标 $totalChapters 章 × $perChapter 字');
  print('模型：$model');

  // 大纲只生成一次：重跑脚本时**绝不能**重新编一份 ——
  // 那会把已写章节的标题与节拍换掉，正文和档案就对不上了（真踩过）。
  final outlineFile = File(args['outline'] ?? 'bin/novels/tuichao.json');
  if (book.chapters.isEmpty || args['reset'] == '1') {
    Map<String, Object?>? outline;
    if (outlineFile.existsSync()) {
      outline = _jsonOf(outlineFile.readAsStringSync());
      if (outline != null) print('大纲：来自 ${outlineFile.path}');
    }
    if (outline == null) {
      outline = await _outline(llm, model, book, totalChapters, perChapter);
      outlineFile.parent.createSync(recursive: true);
      outlineFile.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(outline));
      print('大纲已生成并存档：${outlineFile.path}');
    }
    _applyOutline(store, book, outline);
    book = store.get(book.id) ?? book;
    print('大纲：${book.volumes.length} 卷 / ${book.chapters.length} 章 / '
        '${book.characters.length} 个角色');
  } else {
    print('大纲沿用已有：${book.chapters.length} 章');
  }

  if (args['redigest'] == '1') {
    for (final ch in book.ordered()) {
      final text = store.readChapter(book.id, ch.id).trim();
      if (text.length < 800 || ch.summary.isNotEmpty) continue;
      await _digest(store, llm, book, ch, model, text);
      print('补摘要：第 ${ch.order} 章 —— '
          '${store.get(book.id)?.chapter(ch.id)?.summary ?? ''}');
    }
    book = store.get(book.id) ?? book;
  }

  for (var i = from; i <= to; i++) {
    final idx = i - 1;
    if (idx >= book.chapters.length) break;
    final ch = book.chapters[idx];
    // 已有合格正文就跳过（中断后重跑不重写已完成的章）。
    // 门槛按"合格章节的下限"来，不是按"有没有字"：一次失败的尝试也会留下
    // 几百字，那几百字若不重写，后面每一章都会跟着它跑偏。
    final force = (args['force'] ?? '').split(',').contains('$i');
    if (!force && store.readChapter(book.id, ch.id).trim().length >= 1800) {
      print('第 $i 章已有正文，跳过');
      continue;
    }
    final t0 = DateTime.now();
    await _writeChapter(store, llm, book, ch, model, perChapter);
    final secs = DateTime.now().difference(t0).inSeconds;
    final words = store.get(book.id)?.chapter(ch.id)?.words ?? 0;
    print('第 $i 章《${ch.title}》完成：$words 字 / ${secs}s');
    // 让书的 logline 跟上进度：下一章的上下文里会带"已经写到哪儿"
    final fresh = store.get(book.id)!;
    fresh.logline = _logline(fresh);
    store.save(fresh);
  }

  final done = store.get(book.id)!;
  final words = done.chapters.fold<int>(0, (n, c) => n + c.words);
  print('=== 收工：${done.chapters.where((c) => c.words > 0).length} 章 / '
      '$words 字 ===');
  for (final c in done.ordered()) {
    print('  ${c.id} ${c.display} ${c.words}字 —— ${c.summary}');
  }
  JetHubHost.stop();
}

// ------------------------------------------------------------------ 大纲

Future<Map<String, Object?>> _outline(
  LlmClient llm,
  String model,
  Project book,
  int totalChapters,
  int perChapter,
) async {
  final ask = '''
下面这部小说要写 $totalChapters 章，每章约 $perChapter 字。

【前提，不得改动】年代、地点、人物姓名与职业、沉船这件事本身，都按下面写：
$book.premise

$_style

【分章要求】
1. 四幕：铺垫、深入、翻转、收束。$totalChapters 章要撑住 ${totalChapters * perChapter} 字，
   不要前松后紧，也不要把所有事挤在最后三章。
2. 每章 3–5 条"必须发生的事"，每条不超过 30 字，必须是具体动作、具体发现或具体冲突，
   不许写"继续调查""气氛紧张""真相浮出水面"这类空话。
3. 第 3 章之前埋的线索，第 12 章之前必须有人重新提起一次。
4. 结局说清真相，但留一个人没有被原谅。

【格式】只输出 JSON，不要代码块，不要注释。每个字符串都要短（desc ≤ 28 字，beats 每条 ≤ 30 字），
否则会超出长度被截断：
{
  "logline": "全书一句话，40 字内",
  "characters": [{"name": "苏念", "role": "主角", "desc": "身份+她要什么+她怕什么，28 字内"}],
  "volumes": [{"title": "卷一 · 名字", "summary": "80 字内"}],
  "chapters": [{"title": "章名，不带章号", "beats": ["...", "..."], "cast": ["苏念"]}]
}
''';
  final (reply, _, _) = await llm.call(
    modelRef: model,
    messages: [
      {'role': 'system', 'content': '你是中文长篇小说的结构编辑。只输出 JSON。'},
      {'role': 'user', 'content': ask},
    ],
    temperature: 0.8,
    // 大纲是整条链里唯一"必须一次给全"的输出：给少了会被截断成非法 JSON
    maxTokens: 20000,
    purpose: 'novel.outline',
    bookId: book.id,
  );
  final data = _jsonOf(reply.content);
  if (data == null) {
    throw StateError('大纲不是合法 JSON：\n${reply.content.substring(0, 400)}');
  }
  return data;
}

void _applyOutline(ProjectStoreV2 store, Project book, Map<String, Object?> data) {
  // 换大纲不能把已写的进度抹掉：按 id 记住字数/摘要/指纹，缺字数时从正文重算。
  final old = {for (final c in book.chapters) c.id: c};
  final logline = '${data['logline'] ?? ''}'.trim();
  if (logline.isNotEmpty) book.logline = logline;

  book.characters.clear();
  for (final c in (data['characters'] as List?) ?? const []) {
    if (c is! Map) continue;
    final name = '${c['name'] ?? ''}'.trim();
    if (name.isEmpty) continue;
    book.characters.add(Character(
      id: nextId(book.characters.map((x) => x.id), 'c'),
      name: name,
      role: '${c['role'] ?? ''}'.trim(),
      desc: '${c['desc'] ?? ''}'.trim(),
    ));
  }

  book.volumes.clear();
  var vi = 1;
  for (final v in (data['volumes'] as List?) ?? const []) {
    if (v is! Map) continue;
    book.volumes.add(Volume(
      index: vi++,
      title: '${v['title'] ?? ''}'.trim(),
      summary: '${v['summary'] ?? ''}'.trim(),
    ));
  }

  final chapters = <Chapter>[];
  final total = (data['chapters'] as List?)?.length ?? 0;
  var n = 0;
  for (final c in (data['chapters'] as List?) ?? const []) {
    if (c is! Map) continue;
    n++;
    // 卷按四幕均分；卷标题只用于摘要，不强制与章号严格对齐
    final volume = book.volumes.isEmpty
        ? 1
        : ((n - 1) * book.volumes.length ~/ (total == 0 ? 1 : total)) + 1;
    final id = nextId(chapters.map((x) => x.id), 'ch', width: 3);
    final prev = old[id];
    var words = prev?.words ?? 0;
    final summary = prev?.summary ?? '';
    var hash = prev?.contentHash ?? '';
    if (words == 0) {
      // 正文可能已经在盘上（上一次跑到一半），字数和指纹按文件重算
      final text = store.readChapter(book.id, id).trim();
      if (text.length > 200) {
        words = countWords(text);
        hash = contentHash(text);
      }
    }
    chapters.add(Chapter(
      id: id,
      title: '${c['title'] ?? '第 $n 章'}'.trim(),
      order: n,
      volume: volume,
      summary: summary,
      words: words,
      contentHash: hash,
      beats: [
        for (final b in (c['beats'] as List?) ?? const []) '$b'.trim(),
      ],
      cast: [
        for (final b in (c['cast'] as List?) ?? const []) '$b'.trim(),
      ],
    ));
  }
  book.chapters
    ..clear()
    ..addAll(chapters);
  store.save(book);
}

// ------------------------------------------------------------------ 写章

Future<void> _writeChapter(
  ProjectStoreV2 store,
  LlmClient llm,
  Project book,
  Chapter ch,
  String model,
  int perChapter,
) async {
  final all = book.ordered();
  final pos = all.indexWhere((c) => c.id == ch.id);
  final prev = pos > 0 ? all[pos - 1] : null;
  final prevText = prev == null ? '' : store.readChapter(book.id, prev.id).trim();
  final fresh = store.get(book.id) ?? book;

  final beats = ch.beats.isEmpty ? ['按大纲推进这一章，不要引入新人物。'] : ch.beats;
  final tail = prevText.length > 400
      ? prevText.substring(prevText.length - 400)
      : prevText;

  final instruction = '''
本章要写的事（顺序可调，但每一条都要落地）：
${[for (final b in beats) '· $b'].join('\n')}

$_style
''';

  final pack = assemble(
    fresh,
    task: 'write',
    instruction: instruction,
    chapterId: ch.id,
    previousTail: tail,
  );

  // 任务要求同时放进 system。原因很实在：长篇上下文里"已经发生过什么"的文字量
  // 远大于那几百字指令，只把指令放在最后，模型会顺势把开场重写一遍
  // （第 2 章真的写了"苏念搭中巴到埕头"——她上一章已经在镇上了）。
  final system = '''
${pack.system}

【本章】第 ${pos + 1} 章《${ch.title}》，全书共 ${all.length} 章。
【必须写到】
${[for (final b in beats) '· $b'].join('\n')}

【衔接】上一章的结尾：
$tail

从那个位置往下写。不要重写开场，不要重新介绍已经出场的人，
不要让主角再"刚到埕头"或再"第一次听说海鹭号"。
只输出正文，字数 ${perChapter - 200}–${perChapter + 500}，不要写章号与章名。''';

  Future<String> attempt(double temperature, String hint, String sys) async {
    final (reply, _, _) = await llm.call(
      modelRef: model,
      messages: [
        {'role': 'system', 'content': sys},
        {'role': 'user', 'content': '$hint${pack.userText}'},
      ],
      temperature: temperature,
      // 这是思考型模型：一次思考能吃掉一万多 token，上限给少了
      // 会得到 finish=length + 正文 0 字（第一版就是这样，白花钱）。
      maxTokens: 24000,
      purpose: 'novel.write',
      bookId: book.id,
    );
    final text = _stripFence(reply.content);
    if (text.length < 500) {
      // 空回复要能看出是哪一种：被截断、只有思维链、还是上游给了空 choices。
      stderr.writeln('  正文过短：${text.length} 字 / finish=${reply.finish} '
          '/ out=${reply.usage.output} / reasoning=${reply.reasoning.length} 字');
    }
    return text;
  }

  if (Platform.environment['SNEVOL_DRY'] == '1') {
    stderr.writeln('--- system ---\n$system');
    stderr.writeln('--- user ---\n${pack.userText}');
    stderr.writeln('--- 共 ${pack.chars} 字 / 约 ${pack.tokens} token ---');
    return;
  }

  // 三次尝试，逐次降温并强化要求。这道门是被两次真事故逼出来的：
  // 一次整段跑到别的故事上（"林默回村"），一次把开场重写了一遍。
  const temps = [0.9, 0.72, 0.55];
  String? text;
  for (var i = 0; i < temps.length; i++) {
    final hint = i == 0
        ? ''
        : '继续写第 ${pos + 1} 章，从上一章结尾往下写，不要重写开场。\n\n';
    final got = await attempt(temps[i], hint, system);
    if (_goodEnough(got)) {
      text = got;
      break;
    }
    stderr.writeln('  第 ${pos + 1} 章第 ${i + 1} 次不合格（${got.length} 字）'
        ' 开头：${got.length > 60 ? got.substring(0, 60) : got}');
    // 存一份被拒的稿子：判断"是模型崩了还是判据太严"需要看到原文
    final dump = File('bin/novels/rejected/ch${pos + 1}-$i.txt');
    dump.parent.createSync(recursive: true);
    dump.writeAsStringSync(got);
  }
  if (text == null) {
    throw StateError('第 ${pos + 1} 章连续三次没写出合格的正文');
  }

  // 篇幅不够就续一段：一次生成常常停在两千四五，而"一章"该在三千上下。
  // 续写要求接住当前场景，不许重复、不许收尾 —— 不然会把已经埋好的结尾钩子提前用掉。
  if (text.length < perChapter * 0.9) {
    final shortTail = text.substring(text.length - 400);
    final more = await attempt(
      0.85,
      '',
      '''
${pack.system}

【续写】下面是第 ${pos + 1} 章《${ch.title}》已经写完的部分，结尾是：
$shortTail

接着这个位置再写 ${perChapter - text.length + 200} 字左右，把这一章写完。
不要重复已经写过的内容，不要另起一场，不要总结，不要写"（未完待续）"。
这一章的必写事项里还没落地的，在续写的部分里补上：
${[for (final b in beats) '· $b'].join('\n')}

只输出续写的那部分正文。''',
    );
    if (more.length > 300) {
      text = '${text.trimRight()}\n\n${more.trim()}';
      stderr.writeln('  续写补了 ${more.length} 字 → 共 ${text.length} 字');
    }
  }

  final written = store.writeChapter(book.id, ch.id, text);

  // 章节档案：摘要 + 事实。不做这一步，后一章就只剩"上一章结尾"这一点点记忆。
  await _digest(store, llm, book, written, model, text);
}

Future<void> _digest(
  ProjectStoreV2 store,
  LlmClient llm,
  Project book,
  Chapter ch,
  String model,
  String text,
) async {
  Future<String> ask(String body) async {
    final (reply, _, _) = await llm.call(
      modelRef: model,
      messages: [
        {'role': 'system', 'content': '你是小说编辑，只做章节档案，只输出 JSON。'},
        {'role': 'user', 'content': body},
      ],
      temperature: 0.1,
      maxTokens: 6000,
      purpose: 'novel.digest',
      bookId: book.id,
    );
    return reply.content;
  }

  final full = '''
下面是第 ${ch.order} 章《${ch.title}》的正文。写这一章的档案。

- summary：80 字以内，写清"发生了什么"和"停在哪里"，不评价文笔。
- facts：3–6 条，只写正文里明确确立、后文必须记住的信息，
  格式固定为「主体.属性=值」，例如「第37页.借阅人=郑海生」「铜牌.编号=HL-07」。
- states：主要人物此刻的位置与状态，location 写具体地名。

只输出 JSON，不要代码块：
{"summary":"...","facts":["主体.属性=值"],"states":[{"who":"苏念","location":"","condition":""}]}

正文：
$text
''';

  final data = _jsonOf(await ask(full));
  var summary = '${data?['summary'] ?? ''}'.trim();

  if (summary.isEmpty) {
    // 第一次没解析出来：用更死板的方式要一遍。
    // 不能让摘要静默空着 —— 下一章的上下文全靠它。
    stderr.writeln('  第 ${ch.order} 章摘要解析失败，重试');
    final brief = '''
用一段话（80 字内）概括下面这章，然后列出 3–5 条必须记住的事实。
严格按这个格式，不要别的文字：
SUMMARY: 一句话
FACT: 主体.属性=值

$text
''';
    final raw = await ask(brief);
    for (final line in raw.split('\n')) {
      final t = line.trim();
      if (t.startsWith('SUMMARY:')) {
        summary = t.substring('SUMMARY:'.length).trim();
      }
    }
    // 重试时格式是纯文本，事实单独解析
    final facts2 = <Fact>[];
    for (final line in raw.split('\n')) {
      final t = line.trim();
      if (!t.startsWith('FACT:')) continue;
      final body = t.substring('FACT:'.length).trim();
      final eq = body.indexOf('=');
      if (eq <= 0) continue;
      facts2.add(Fact(
        key: body.substring(0, eq).trim(),
        value: body.substring(eq + 1).trim(),
        chapter: ch.id,
        sourceHash: ch.contentHash,
      ));
    }
    if (facts2.isNotEmpty) store.appendFacts(book.id, facts2);
  }

  if (summary.isNotEmpty) {
    store.setSummary(book.id, ch.id, summary);
  } else {
    // 两次都失败：写一个能看出问题的占位，而不是留空让人以为没跑
    store.setSummary(book.id, ch.id, '（本章摘要生成失败）');
    stderr.writeln('  第 ${ch.order} 章摘要两次都没解析出来');
  }

  final facts = <Fact>[];
  for (final f in (data?['facts'] as List?) ?? const []) {
    final line = '$f'.trim();
    final eq = line.indexOf('=');
    if (eq <= 0) continue;
    facts.add(Fact(
      key: line.substring(0, eq).trim(),
      value: line.substring(eq + 1).trim(),
      chapter: ch.id,
      sourceHash: ch.contentHash,
    ));
  }
  if (facts.isNotEmpty) store.appendFacts(book.id, facts);

  final states = <CharState>[];
  for (final s in (data?['states'] as List?) ?? const []) {
    if (s is! Map) continue;
    final who = '${s['who'] ?? ''}'.trim();
    if (who.isEmpty) continue;
    states.add(CharState(
      character: who,
      chapter: ch.id,
      location: '${s['location'] ?? ''}'.trim(),
      condition: '${s['condition'] ?? ''}'.trim(),
      sourceHash: ch.contentHash,
    ));
  }
  if (states.isNotEmpty) store.appendStates(book.id, states);
}

// ------------------------------------------------------------------ 杂项

Project _openOrCreate(ProjectStoreV2 store, String title) {
  for (final p in store.listProjects()) {
    if (p.title == title) return store.get(p.id) ?? p;
  }
  return store.create(title, premise: _premise.trim(), genre: '悬疑');
}

String _logline(Project book) {
  final done = book.ordered().where((c) => c.words > 0).toList();
  if (done.isEmpty) return book.logline;
  final last = done.last;
  return '已写到第 ${last.order} 章《${last.title}》/ 共 ${book.chapters.length} 章。'
      '${last.summary}';
}

Map<String, Object?>? _jsonOf(String raw) {
  final s = _stripFence(raw);
  final a = s.indexOf('{');
  final b = s.lastIndexOf('}');
  if (a < 0 || b <= a) return null;
  try {
    final v = jsonDecode(s.substring(a, b + 1));
    return v is Map ? v.map((k, x) => MapEntry('$k', x)) : null;
  } on FormatException {
    return null;
  }
}

/// 正文合格判据：够长 + 写的是这本书。
///
/// 判据故意只到"这本书"这一层，不要求出现某个具体人物：
/// 中文正文里"苏念"常被写成"她"，"陈默"常被写成"陈师傅"，
/// 按全名卡会误杀正常稿子。真正要拦的是**整段跑到别的故事上**
/// （真的发生过：一段"林默回村"被当成第 2 章存了下来）。
bool _goodEnough(String text) {
  if (text.length < 1800) return false;
  const anchors = ['苏念', '海鹭', '埕头', '苏晴'];
  return anchors.any(text.contains);
}

String _stripFence(String raw) {
  var s = raw.trim();
  if (s.startsWith('```')) {
    final nl = s.indexOf('\n');
    s = nl < 0 ? s : s.substring(nl + 1);
    final end = s.lastIndexOf('```');
    if (end >= 0) s = s.substring(0, end);
  }
  return s.trim();
}

Map<String, String> _parseArgs(List<String> argv) {
  final out = <String, String>{};
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    if (!a.startsWith('--')) continue;
    final key = a.substring(2);
    if (i + 1 < argv.length && !argv[i + 1].startsWith('--')) {
      out[key] = argv[++i];
    } else {
      out[key] = '1';
    }
  }
  return out;
}
