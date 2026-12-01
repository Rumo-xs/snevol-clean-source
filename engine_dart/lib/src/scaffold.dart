/// 从零建书：一次调用把整本书的骨架落进项目。
///
/// 为什么要有这个工具，而不是让模型逐个 `write_knowledge` / `create_chapter`：
///
/// 1. **一次性**。骨架有五份文档 + N 张角色卡 + N 章蓝图 + 若干伏笔。
///    逐个调用是几十次往返，模型还会在中途忘记「还剩哪几份没写」。
/// 2. **结构对得上**。章节蓝图里的章号、登场角色必须和项目里真实的
///    chapter id / character id 对齐，否则后面写正文时「谁在场」全是空。
///    只有在这里才能一次拿到全部映射。
/// 3. **可重入**。用户改完大纲再让模型「重建骨架」时，按标题/章号覆盖，
///    不产生第二份《全书大纲》、也不重复建章节。
library;

import 'knowledge.dart';
import 'models.dart';
import 'store_api.dart';

/// 骨架落在知识库的哪个分组里。与「固有知识库」并列，但内容由模型生成。
const String scaffoldGroup = '骨架';

const String outlineDocTitle = '全书大纲';
const String castDocTitle = '角色卡';
const String blueprintDocTitle = '章节蓝图';
const String debtDocTitle = '伏笔设计';
const String stateDocTitle = '角色状态';

/// 判断这本书是否已经有骨架。写正文的门禁就看它。
bool hasSkeleton(StoreApi store, String pid) {
  final book = store.get(pid);
  if (book == null) return false;
  if (book.chapters.isNotEmpty) return true;
  final kb = KnowledgeBase(store);
  final docs = kb.listDocs(pid).where((d) => d.group == scaffoldGroup).length;
  return docs >= 3;
}

String _s(Map<String, Object?> a, String k) => '${a[k] ?? ''}'.trim();

List<Map<String, Object?>> _rows(Map<String, Object?> a, String k) {
  final raw = a[k];
  if (raw is! List) return const [];
  return [
    for (final e in raw)
      if (e is Map) e.map((key, v) => MapEntry('$key', v))
  ];
}

String _cell(Object? v) {
  final s = '${v ?? ''}'.replaceAll('\n', ' ').replaceAll('|', '／').trim();
  return s.isEmpty ? '—' : s;
}

String _nextId(Iterable<String> ids, String prefix, {int width = 0}) {
  var max = 0;
  for (final id in ids) {
    final n = int.tryParse(id.replaceAll(RegExp(r'^[a-z]+'), ''));
    if (n != null && n > max) max = n;
  }
  final next = max + 1;
  return '$prefix${width > 0 ? next.toString().padLeft(width, '0') : next}';
}

/// 建/更新骨架。返回给模型看的回执（含下一步该干什么）。
String scaffoldBook(StoreApi store, String pid, Map<String, Object?> args) {
  final book = store.get(pid);
  if (book == null) return '错误：找不到这本书 $pid';

  final logline = _s(args, 'logline');
  final genre = _s(args, 'genre');
  final audience = _s(args, 'audience');
  final rawThemes = args['themes'];
  final themes = rawThemes is List ? [for (final t in rawThemes) '$t'.trim()] : <String>[];
  final outline = _s(args, 'outline');
  final characters = _rows(args, 'characters');
  final chapters = _rows(args, 'chapters');
  final debts = _rows(args, 'debts');
  final states = _rows(args, 'states');

  // ---- 1. 角色先落地：蓝图里的「登场」要按名字换成 id ----
  final idByName = <String, String>{};
  for (final c in book.characters) {
    idByName[c.name] = c.id;
  }
  for (final row in characters) {
    final name = '${row['name'] ?? ''}'.trim();
    if (name.isEmpty) continue;
    Character? ch;
    for (final c in book.characters) {
      if (c.name == name) {
        ch = c;
        break;
      }
    }
    if (ch == null) {
      ch = Character(
        id: _nextId(book.characters.map((c) => c.id), 'c'),
        name: name,
      );
      book.characters.add(ch);
    }
    void put(String key, void Function(String) apply) {
      final v = '${row[key] ?? ''}'.trim();
      if (v.isNotEmpty) apply(v);
    }

    put('role', (v) => ch!.role = v);
    put('desc', (v) => ch!.desc = v);
    put('want', (v) => ch!.want = v);
    put('flaw', (v) => ch!.flaw = v);
    put('voice', (v) => ch!.voice = v);
    put('speech', (v) => ch!.speech = v);
    put('relations', (v) => ch!.relations = v);
    put('status', (v) => ch!.status = v);
    put('location', (v) => ch!.location = v);
    idByName[name] = ch.id;
  }

  // ---- 2. 章节：按蓝图建出来（已有章号就复用，不重复建） ----
  final madeChapters = <String>[];
  for (var i = 0; i < chapters.length; i++) {
    final row = chapters[i];
    final title = '${row['title'] ?? ''}'.trim();
    final summary = '${row['summary'] ?? ''}'.trim();
    final wantOrder = int.tryParse('${row['no'] ?? ''}') ?? (i + 1);
    Chapter? ch;
    for (final c in book.chapters) {
      if (c.order == wantOrder) {
        ch = c;
        break;
      }
    }
    if (ch == null) {
      // **不能调 store.addChapter**：它会自己重读一遍 book、自己 save，
      // 而我们手里这份 book 是在那之前取的 —— 最后一次 save(book) 会把刚建的
      // 章节整个覆盖掉（实测：文档建好了，章节 0 章）。
      // 所以章节对象直接造进这份 book，最后只落一次盘。
      var order = wantOrder;
      var cid = 'ch${order.toString().padLeft(3, '0')}';
      final used = {for (final x in book.chapters) x.id};
      while (used.contains(cid)) {
        order++;
        cid = 'ch${order.toString().padLeft(3, '0')}';
      }
      ch = Chapter(
        id: cid,
        title: title.isEmpty ? '第 $order 章' : title,
        order: order,
        volume: int.tryParse('${row['volume'] ?? ''}') ?? 1,
      );
      book.chapters.add(ch);
      madeChapters.add('${ch.id} ${ch.display}');
    } else if (title.isNotEmpty && ch.title != title) {
      ch.title = title;
    }
    if (summary.isNotEmpty) ch.summary = summary;
    // 蓝图三件：缺了它们，写作器只能自己编时间和地点，蓝图等于没有
    final t3 = '${row['time'] ?? ''}'.trim();
    final p3 = '${row['place'] ?? ''}'.trim();
    final u3 = '${row['purpose'] ?? ''}'.trim();
    if (t3.isNotEmpty) ch.time = t3;
    if (p3.isNotEmpty) ch.place = p3;
    if (u3.isNotEmpty) ch.purpose = u3;
    final castNames = [
      for (final n in (row['cast'] is List ? row['cast'] as List : const []))
        '${n}'.trim()
    ].where((n) => n.isNotEmpty);
    final castIds = <String>[
      for (final n in castNames)
        if (idByName[n] != null) idByName[n]!
    ];
    if (castIds.isNotEmpty) ch.cast = castIds;
    final pov = '${row['pov'] ?? ''}'.trim();
    if (pov.isNotEmpty && idByName[pov] != null) ch.pov = idByName[pov]!;
  }

  // ---- 3. 伏笔 ----
  for (final row in debts) {
    final name = '${row['name'] ?? ''}'.trim();
    if (name.isEmpty) continue;
    Debt? d;
    for (final x in book.debts) {
      if (x.name == name) {
        d = x;
        break;
      }
    }
    if (d == null) {
      d = Debt(
        id: _nextId(book.debts.map((x) => x.id), 'd', width: 3),
        name: name,
      );
      book.debts.add(d);
    }
    final plant = '${row['plant'] ?? row['planted'] ?? ''}'.trim();
    final due = '${row['due'] ?? ''}'.trim();
    if (plant.isNotEmpty) d.planted = plant;
    if (due.isNotEmpty) d.due = due;
  }

  final kb0 = KnowledgeBase(store, actor: 'agent');

  // ---- 4. 项目字段 ----
  if (logline.isNotEmpty) book.logline = logline;
  if (genre.isNotEmpty) book.genre = genre;
  store.save(book);

  // ---- 5. 五份文档 ----
  final kb = kb0;
  kb.createGroup(pid, scaffoldGroup);

  // 只补几章蓝图时，outline 是空的 —— 这时必须把上一版大纲正文原样带回来，
  // 否则一次局部调用就把第一卷的主线描述洗成「待补」。
  final body = outline.isNotEmpty ? outline : _prevOutlineBody(kb0, pid);
  // 局部补蓝图时，args 里没有题材/受众 —— 别把表头洗成「待定」：
  // 书上有就用书上的，书上没有就沿用上一版表头。
  final prevMeta = _prevMeta(kb0, pid);
  final hLogline = logline.isNotEmpty
      ? logline
      : (book.logline.isNotEmpty ? book.logline : (prevMeta['一句话故事'] ?? ''));
  final hGenre = genre.isNotEmpty
      ? genre
      : (book.genre.isNotEmpty ? book.genre : (prevMeta['题材'] ?? ''));
  final hAudience = audience.isNotEmpty ? audience : (prevMeta['受众'] ?? '');
  final hThemes = themes.isNotEmpty
      ? themes.join(' / ')
      : (prevMeta['主题'] ?? '');
  final outlineText = StringBuffer()
    ..writeln('# ${book.title} · 全书大纲')
    ..writeln()
    ..writeln('- 一句话故事：${hLogline.isEmpty ? '（待定）' : hLogline}')
    ..writeln('- 题材：${hGenre.isEmpty ? '（待定）' : hGenre}')
    ..writeln('- 受众：${hAudience.isEmpty ? '（待定）' : hAudience}')
    ..writeln('- 主题：${hThemes.isEmpty ? '（待定）' : hThemes}')
    ..writeln()
    ..writeln('## 大纲正文')
    ..writeln()
    ..writeln(body.isEmpty ? '（待补）' : body);

  final castText = StringBuffer()
    ..writeln('# 角色卡')
    ..writeln()
    ..writeln('| 角色 | 定位 | 想要 | 缺陷 | 说话方式 | 关系 |')
    ..writeln('|---|---|---|---|---|---|');
  for (final c in book.characters) {
    castText.writeln('| ${_cell(c.name)} | ${_cell(c.role)} | ${_cell(c.want)} '
        '| ${_cell(c.flaw)} | ${_cell(c.voice.isEmpty ? c.speech : c.voice)} '
        '| ${_cell(c.relations)} |');
  }

  final bp = StringBuffer()
    ..writeln('# 章节蓝图')
    ..writeln()
    ..writeln('| 章 | 标题 | 要发生的事 | 登场 | 时间 | 地点 | 作用 |')
    ..writeln('|---|---|---|---|---|---|---|');
  for (final c in (book.chapters.toList()..sort((a, b) => a.order.compareTo(b.order)))) {
    final nameById = {for (final x in book.characters) x.id: x.name};
    final cast = c.cast.isEmpty ? '—' : castNamesOf(c, nameById);
    bp.writeln('| ${c.id} | ${_cell(c.title)} | ${_cell(c.summary)} '
        '| ${_cell(cast)} | ${_cell(c.time)} | ${_cell(c.place)} | ${_cell(c.purpose)} |');
  }

  final debtText = StringBuffer()
    ..writeln('# 伏笔设计')
    ..writeln()
    ..writeln('| 伏笔 | 埋设 | 计划回收 | 备注 |')
    ..writeln('|---|---|---|---|');
  for (final d in book.debts) {
    debtText.writeln('| ${_cell(d.name)} | ${_cell(d.planted)} '
        '| ${_cell(d.due)} | ${_cell(d.note)} |');
  }

  final stateText = StringBuffer()
    ..writeln('# 角色状态')
    ..writeln()
    ..writeln('| 角色 | 状态 | 位置 |')
    ..writeln('|---|---|---|');
  final stateByName = {
    for (final r in states) '${r['name'] ?? ''}'.trim(): r
  };
  for (final c in book.characters) {
    final r = stateByName[c.name];
    stateText.writeln('| ${_cell(c.name)} | '
        '${_cell(r == null ? c.status : '${r['status'] ?? c.status}')} | '
        '${_cell(r == null ? c.location : '${r['location'] ?? c.location}')} |');
  }

  final written = <String>[];
  void upsert(String title, String text, {bool always = false}) {
    final existing = _firstDoc(kb, pid, title);
    if (existing == null) {
      final id = kb.addDoc(pid,
          title: title, text: text, group: scaffoldGroup, source: 'ai', always: always);
      written.add('$id $title（新建）');
    } else {
      kb.updateDoc(pid, existing.id, text: text);
      written.add('${existing.id} $title（更新）');
    }
  }

  // 只改大纲时别把已有大纲洗成「待定」：用户第二次只补几章蓝图是常态，
  // 那种调用不该动到第一卷的主线描述。
  if (logline.isNotEmpty ||
      genre.isNotEmpty ||
      audience.isNotEmpty ||
      outline.isNotEmpty ||
      themes.isNotEmpty ||
      _firstDoc(kb, pid, outlineDocTitle) == null) {
    upsert(outlineDocTitle, outlineText.toString());
  }
  upsert(castDocTitle, castText.toString());
  upsert(blueprintDocTitle, bp.toString());
  upsert(debtDocTitle, debtText.toString());
  upsert(stateDocTitle, stateText.toString());

  return '骨架已落地（分组「$scaffoldGroup」）：\n'
      '- 文档：${written.join('；')}\n'
      '- 章节：${book.chapters.length} 章'
      '${madeChapters.isEmpty ? '（复用已有，未新建）' : '，本次新建 ${madeChapters.length} 章：${madeChapters.take(5).join('、')}'
          '${madeChapters.length > 5 ? '…' : ''}'}\n'
      '- 角色：${book.characters.length} 个；伏笔：${book.debts.length} 条\n'
      '下一步：把骨架摘要给用户看，等他确认或调整。**确认之前不要写正文**。';
}

/// 取上一版大纲表头里的四项（局部更新时用来兜底）。
Map<String, String> _prevMeta(KnowledgeBase kb, String pid) {
  final d = _firstDoc(kb, pid, outlineDocTitle);
  if (d == null) return const {};
  final out = <String, String>{};
  for (final line in kb.readText(pid, d.id).split('\n')) {
    for (final k in const ['一句话故事', '题材', '受众', '主题']) {
      final prefix = '- $k：';
      if (line.startsWith(prefix)) out[k] = line.substring(prefix.length).trim();
    }
  }
  return out;
}

/// 取上一版大纲正文（`## 大纲正文` 之后的部分）。
String _prevOutlineBody(KnowledgeBase kb, String pid) {
  final d = _firstDoc(kb, pid, outlineDocTitle);
  if (d == null) return '';
  const marker = '## 大纲正文';
  final text = kb.readText(pid, d.id);
  final i = text.indexOf(marker);
  if (i < 0) return '';
  return text.substring(i + marker.length).trim();
}

KDoc? _firstDoc(KnowledgeBase kb, String pid, String title) {
  for (final d in kb.listDocs(pid)) {
    if (d.group == scaffoldGroup && d.title == title) return d;
  }
  return null;
}

/// 蓝图里「登场」一列：把角色 id 换回人名。
String castNamesOf(Chapter c, Map<String, String> nameById) {
  final names = [
    for (final id in c.cast)
      if (nameById[id] != null) nameById[id]!
  ];
  return names.isEmpty ? '—' : names.join('、');
}
