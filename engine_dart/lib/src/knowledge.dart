/// 知识库：导入的设定资料 → 分块 → 中文 BM25 检索。
///
/// 与 Python 版共用同一份落盘结构（`knowledge/index.json` + `text/k001.md`），
/// 所以两边可以互相读：Python 导的资料 Dart 能搜，反之亦然。
///
/// 刻意**不落盘分块与倒排索引**：一本十万字的资料，索引比原文还大，
/// 而重建一次只要几十毫秒。启动时按需构建、进程内缓存（按文件 mtime 失效）。
library;

import 'dart:io';
import 'dart:math' as math;

import 'global_knowledge.dart';
import 'ids.dart';
import 'json_writer.dart';
import 'revs.dart';
import 'store_api.dart';
import 'textio.dart' as textio;

class KDoc {
  KDoc({
    required this.id,
    this.title = '',
    this.kind = 'doc',
    this.scope = 'global',
    this.scopeRef = '',
    this.group = '',
    List<String>? tags,
    this.source = 'paste',
    this.origin = '',
    this.enabled = true,
    this.always = false,
    this.shared = false,
    this.chars = 0,
    this.chunks = 0,
    this.created = 0,
    this.updated = 0,
    this.hash = '',
    this.note = '',
  }) : tags = tags ?? <String>[];

  final String id;
  String title;
  String kind;
  String scope;
  String scopeRef;

  /// 分组名（界面上的可折叠分组）。空串 = 未分组。
  ///
  /// 刻意做成**字符串而不是外键**：分组是给人看的一层归类，不是第二套权限模型。
  /// 用外键的话，删组要不要连文档一起删、改名要不要级联，每个问题都会长出新分支；
  /// 而字符串天然满足「改名就是批量改字段」「删组就是清空字段」。
  String group;
  List<String> tags;
  String source;
  String origin;
  bool enabled;

  /// 每次写作都注入（适合 500 字以内的硬设定）。
  bool always;

  /// 是否共享到全局库。
  ///
  /// **这是个标记，不是一次复制**：勾上之后全局库列表里出现一条
  /// `~<pid>/<kid>` 的引用条目，读的时候现读本书的正文 ——
  /// 所以在本项目里改，全局那边立刻就是新的。
  bool shared;
  int chars;
  int chunks;
  double created;
  double updated;
  String hash;
  String note;

  factory KDoc.fromJson(Map<String, Object?> j) => KDoc(
        id: '${j['id'] ?? ''}',
        title: '${j['title'] ?? ''}',
        kind: '${j['kind'] ?? 'doc'}',
        scope: '${j['scope'] ?? 'global'}',
        scopeRef: '${j['scope_ref'] ?? ''}',
        group: '${j['group'] ?? ''}',
        tags: [for (final t in (j['tags'] as List?) ?? const []) '$t'],
        source: '${j['source'] ?? 'paste'}',
        origin: '${j['origin'] ?? ''}',
        enabled: j['enabled'] != false,
        always: j['always'] == true,
        shared: j['shared'] == true,
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        chunks: (j['chunks'] as num?)?.toInt() ?? 0,
        created: (j['created'] as num?)?.toDouble() ?? 0,
        updated: (j['updated'] as num?)?.toDouble() ?? 0,
        hash: '${j['hash'] ?? ''}',
        note: '${j['note'] ?? ''}',
      );

  /// 与 Python 的字段顺序一致（两边都写这个文件时 diff 才有意义）。
  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'kind': kind,
        'scope': scope,
        'scope_ref': scopeRef,
        'group': group,
        'tags': tags,
        'source': source,
        'origin': origin,
        'enabled': enabled,
        'always': always,
        if (shared) 'shared': true,
        'chars': chars,
        'chunks': chunks,
        'created': created,
        'updated': updated,
        'hash': hash,
        'note': note,
      };
}

class Chunk {
  Chunk({required this.docId, required this.title, required this.idx,
      required this.heading, required this.text,
      this.source = 'project', this.project = ''});

  final String docId;
  final String title;
  final int idx;

  /// `project` / `global`。检索合并时用来标出处。
  final String source;
  final String project;

  /// 所在小节路径（`第一章 > 人物`），给模型标出处用。
  final String heading;
  final String text;

  String get label => heading.isEmpty ? title : '$title · $heading';
}

// ---------------------------------------------------------------- 分块

const int minChunk = 24;
const int maxChunk = 600;

/// 按 Markdown 标题 + 空行切，再合并到 ~600 字。
/// 太短的碎片（<24 字）并进上一块，避免检索出一堆半句话。
List<Chunk> chunkText(String docId, String title, String text) {
  final out = <Chunk>[];
  var heading = '';
  final buf = StringBuffer();

  void flush() {
    final body = buf.toString().trim();
    buf.clear();
    out.add(Chunk(docId: docId, title: title, idx: out.length,
        heading: heading, text: body));
  }

  for (final raw in text.split('\n')) {
    final line = raw.trimRight();
    final m = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(line);
    if (m != null) {
      // 只在上面积够长时才切块。**不能清空**：短小节（一行设定）直接丢掉，
      // 用户会看到"明明写了却搜不到"。短的就并进下一节，标题取下一节。
      if (buf.toString().trim().length >= minChunk) flush();
      heading = m.group(2)!.trim();
      continue;
    }
    buf.writeln(line);
    if (buf.length > maxChunk) flush();
  }
  if (buf.toString().trim().isNotEmpty) flush();

  final kept = [
    for (final c in out)
      if (c.text.trim().length >= minChunk)
        Chunk(docId: c.docId, title: c.title, idx: c.idx, heading: c.heading,
            text: c.text.trim()),
  ];
  // 整篇都很短（一行设定、一条名词解释）时不能返回空 —— 否则用户写了东西却搜不到，
  // 而且界面上看不出任何异常。短就短，保留整篇当一块。
  if (kept.isEmpty && text.trim().isNotEmpty) {
    return [Chunk(docId: docId, title: title, idx: 0, heading: heading,
        text: text.trim())];
  }
  return kept;
}

// ---------------------------------------------------------------- 检索

class Hit {
  Hit({required this.docId, required this.title, required this.heading,
      required this.text, required this.score,
      this.source = 'project', this.project = ''});

  final String docId;
  final String title;
  final String heading;
  final String text;
  final double score;

  /// `project` = 本书私有；`global` = 全局共享库（看 `project` 判断是不是本书共享出去的）。
  final String source;
  final String project;

  String get label {
    final base = heading.isEmpty ? title : '$title · $heading';
    // 全局来的要标出处：写第 90 章时看到一段设定，得能分清是不是自己书里的
    if (source == 'global') {
      return project.isEmpty ? '全局｜$base' : '全局｜来自《$project》｜$base';
    }
    return base;
  }

  String get snippet {
    final t = text.replaceAll(RegExp(r'\s+'), ' ');
    return t.length <= 160 ? t : '${t.substring(0, 160)}…';
  }
}

/// 中文分词：CJK 用 bigram，拉丁/数字用整词。这是检索效果的关键 ——
/// 不切词直接子串匹配，高频虚词会把结果淹没；jieba 那种词典在 Dart 侧太重。
List<String> tokenize(String text) {
  final out = <String>[];
  final lower = text.toLowerCase();
  final cjk = RegExp(r'[\u4e00-\u9fff]+');
  final latin = RegExp(r'[a-z0-9_]+');
  for (final m in cjk.allMatches(lower)) {
    final run = m.group(0)!;
    if (run.length == 1) {
      out.add(run);
      continue;
    }
    for (var i = 0; i + 1 < run.length; i++) {
      out.add(run.substring(i, i + 2));
    }
  }
  for (final m in latin.allMatches(lower)) {
    out.add(m.group(0)!);
  }
  return out;
}

class _Index {
  _Index(this.chunks, this.postings, this.df, this.avgdl);

  final List<Chunk> chunks;

  /// term → {chunk 下标: 词频}
  final Map<String, Map<int, int>> postings;
  final Map<String, int> df;
  final double avgdl;
  final Map<String, double> _cache = {};

  double idf(String term) => _cache.putIfAbsent(term, () {
        final n = chunks.length;
        final d = df[term] ?? 0;
        return math.log(1 + (n - d + 0.5) / (d + 0.5));
      });

  int lengthOf(int i) => tokenize(chunks[i].text).length;
}

/// 保留分组名。与 `builtin.dart` 的 `builtinGroup` 同值 ——
/// 这里单独声明是为了不让 knowledge.dart 反向依赖 builtin.dart。
const String builtinGroupName = '固有知识库';

class KnowledgeBase {
  KnowledgeBase(this.store, {this.actor = 'ui'});

  final StoreApi store;

  /// 谁在改：`ui` / `agent` / `agent:editor` / `import`。版本链靠它记「谁」。
  /// 调用方（路由层 / 工具层）负责设置，默认按界面操作算。
  final String actor;

  late final RevStore _revs = RevStore(store.root);

  static const double _k1 = 1.2;
  static const double _b = 0.75;

  _Index? _index;
  String _indexKey = '';

  /// 全局库索引的缓存（按内容指纹失效）。
  _Index? _gIndex;
  String _gKey = '';

  String root(String pid) => '${store.root}/$pid/knowledge';
  String indexFile(String pid) => '${root(pid)}/index.json';
  String textFile(String pid, String kid) => '${root(pid)}/text/$kid.md';
  String revsFile(String pid) => '${root(pid)}/revs.json';

  List<KDoc> listDocs(String pid) {
    final f = File(indexFile(pid));
    if (!f.existsSync()) return const [];
    final data = textio.readJson(f);
    if (data is! Map) return const [];
    return [
      for (final d in (data['docs'] as List?) ?? const [])
        if (d is Map) KDoc.fromJson(d.map((k, v) => MapEntry('$k', v))),
    ];
  }

  void _saveDocs(String pid, List<KDoc> docs, {List<String>? groups}) {
    Directory('${root(pid)}/text').createSync(recursive: true);
    Directory('${root(pid)}/originals').createSync(recursive: true);
    // 分组名单单独存：空组没有任何文档承载，只能挂在 manifest 上。
    // 不传就沿用文件里已有的 —— 否则每存一次文档，刚建的空组就没了。
    final keep = groups ?? groupList(pid);
    final payload = writeJson({
      'version': 1,
      'docs': [for (final d in docs) d.toJson()],
      if (keep.isNotEmpty) 'groups': keep,
    });
    final f = File(indexFile(pid));
    final tmp = File('${indexFile(pid)}.tmp');
    tmp.writeAsStringSync(payload, flush: true);
    try {
      tmp.renameSync(f.path);
    } on FileSystemException {
      f.writeAsStringSync(payload, flush: true);
      try {
        tmp.deleteSync();
      } on FileSystemException {
        // 忽略
      }
    }
    _index = null;                          // 让下一次检索重建
  }

  /// 分组名单（含**空组**），按建立顺序。
  ///
  /// 为什么名单要单独存：分组是字符串字段，一个还没放东西的组没有任何文档
  /// 承载它 —— 不给它一块地方，用户建完组一刷新就没了。
  List<String> groupList(String pid) {
    final f = File(indexFile(pid));
    if (!f.existsSync()) return const [];
    final data = textio.readJson(f);
    if (data is! Map) return const [];
    return [
      for (final g in (data['groups'] as List?) ?? const [])
        if ('$g'.trim().isNotEmpty) '$g'
    ];
  }

  /// 建组（幂等）。返回完整名单。
  List<String> createGroup(String pid, String name) {
    final n = name.trim();
    if (n.isEmpty) return groupList(pid);
    final names = [...groupList(pid)];
    if (names.contains(n)) return names;
    names.add(n);
    _saveDocs(pid, listDocs(pid), groups: names);
    return names;
  }

  /// 把某个组挪到名单最前面（幂等）。保留分组用它保证自己永远是第一个。
  ///
  /// 老书的「固有知识库」是后补的，直接 createGroup 会被追加到末尾 ——
  /// 界面上就变成「用户自己的组在前、系统的在后」，与新建书不一致。
  List<String> promoteGroup(String pid, String name) {
    final n = name.trim();
    final names = [...groupList(pid)];
    if (n.isEmpty || !names.contains(n)) return names;
    if (names.first == n) return names;
    names.remove(n);
    names.insert(0, n);
    _saveDocs(pid, listDocs(pid), groups: names);
    return names;
  }

  /// 改名：组内文档一起改。返回受影响的篇数（0 表示没有这个组）。
  int renameGroup(String pid, String from, String to) {
    final src = from.trim();
    final dst = to.trim();
    if (src.isEmpty || src == dst) return 0;
    // 保留分组：允许改名会让「必须记忆」失去归属
    if (src == builtinGroupName) {
      throw ArgumentError('「$builtinGroupName」是保留分组，不能改名');
    }
    final docs = [...listDocs(pid)];
    var n = 0;
    for (final d in docs) {
      if (d.group == src) {
        d.group = dst;
        n++;
      }
    }
    final names = [
      for (final g in groupList(pid))
        if (g != src) g
    ];
    if (dst.isNotEmpty && !names.contains(dst)) names.add(dst);
    _saveDocs(pid, docs, groups: names);
    return n;
  }

  /// 解散：组里的资料退回未分组，名单里去掉。返回退回的篇数。
  int dissolveGroup(String pid, String name) {
    final src = name.trim();
    if (src.isEmpty) return 0;
    if (src == builtinGroupName) {
      throw ArgumentError('「$builtinGroupName」是保留分组，不能解散');
    }
    final docs = [...listDocs(pid)];
    var n = 0;
    for (final d in docs) {
      if (d.group == src) {
        d.group = '';
        n++;
      }
    }
    _saveDocs(pid, docs, groups: [
      for (final g in groupList(pid))
        if (g != src) g
    ]);
    return n;
  }

  /// 批量指派。`group` 传空串 = 退回未分组。返回真正改动的篇数。
  int assignGroup(String pid, List<String> ids, String group) {
    final want = ids.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (want.isEmpty) return 0;
    final dst = group.trim();
    final docs = [...listDocs(pid)];
    var n = 0;
    for (final d in docs) {
      if (want.contains(d.id) && d.group != dst) {
        d.group = dst;
        n++;
      }
    }
    final names = [...groupList(pid)];
    if (dst.isNotEmpty && !names.contains(dst)) names.add(dst);
    if (n > 0 || dst.isNotEmpty) _saveDocs(pid, docs, groups: names);
    return n;
  }

  String readText(String pid, String kid) {
    if (!RegExp(r'^k\d{3,}$').hasMatch(kid)) return '';
    return textio.readText(File(textFile(pid, kid)));
  }

  /// 知识库的**索引块**：只给「id｜标题｜字数｜首行摘要」，不给全文。
  ///
  /// 为什么不全量注入：一本书的设定动辄上万字，全塞进去每轮都要烧一次；
  /// 而模型真正需要的只是"知道有什么"，具体细节用 read_knowledge / grep 现取。
  /// 标了「常驻」的那些再额外给一段开头 —— 硬设定通常写在最前面。
  String indexBlock(String pid, {int briefChars = 60, int alwaysChars = 300}) {
    final docs = [
      for (final d in listDocs(pid))
        if (d.enabled) d
    ];
    if (docs.isEmpty) return '';

    final buf = StringBuffer('【知识库】共 ${docs.length} 篇，需要细节就取用：\n');
    for (final d in docs) {
      buf.write('- ${d.id}｜${d.title}｜${d.chars} 字');
      if (d.tags.isNotEmpty) buf.write('｜标签：${d.tags.join('/')}');
      if (d.always) buf.write('｜常驻');
      buf.writeln();

      String text = '';
      try {
        text = readText(pid, d.id);
      } catch (_) {
        continue;
      }
      final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (flat.isEmpty) continue;

      // 常驻的多给一段正文；其余只留一句，够判断"要不要读"就行
      final want = d.always ? alwaysChars : briefChars;
      final head = flat.length > want ? '${flat.substring(0, want)}…' : flat;
      buf.writeln('  $head');
    }

    // 全局共享库：只给 id + 标题 + 来源，不给摘要。
    // 它通常不多，但也不该因为"可能有用"就把上下文撑满 ——
    // 有标题就够判断要不要 read_knowledge 了。
    try {
      final global = GlobalKnowledge(store).list();
      if (global.isNotEmpty) {
        buf.writeln('\n【全局共享库】共 ${global.length} 篇（读取不需要授权，写入要用户确认）：');
        for (final d in global) {
          final from = d['origin'] == 'ref' ? '来自《${d['project']}》' : '全局自有';
          buf.writeln('- ${d['id']}｜${d['title']}｜$from');
        }
      }
    } catch (_) {
      // 全局库读不到不影响本书的知识索引
    }

    return buf.toString().trim();
  }

  /// 新增一篇资料。返回文档 id。
  String addDoc(
    String pid, {
    required String title,
    required String text,
    String kind = 'doc',
    String scope = 'global',
    String scopeRef = '',
    String group = '',
    List<String> tags = const [],
    bool always = false,
    String source = 'paste',
    String origin = '',
    String note = '',
  }) {
    if (!validPid(pid)) throw ArgumentError('非法的项目 id: $pid');
    final docs = [...listDocs(pid)];
    var n = 1;
    while (docs.any((d) => d.id == 'k${n.toString().padLeft(3, '0')}')) {
      n++;
    }
    final id = 'k${n.toString().padLeft(3, '0')}';
    final chunks = chunkText(id, title, text);
    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    final doc = KDoc(
      id: id,
      title: title.trim().isEmpty ? id : title.trim(),
      kind: kind,
      scope: scope,
      scopeRef: scopeRef,
      group: group.trim(),
      tags: tags,
      source: source,
      origin: origin,
      always: always,
      chars: text.replaceAll(RegExp(r'\s'), '').length,
      chunks: chunks.length,
      created: now,
      updated: now,
      hash: _shortHash(text),
      note: note.trim(),
    );
    Directory('${root(pid)}/text').createSync(recursive: true);
    File(textFile(pid, id)).writeAsStringSync(text, flush: true);
    final names = [...groupList(pid)];
    if (doc.group.isNotEmpty && !names.contains(doc.group)) names.add(doc.group);
    _saveDocs(pid, [...docs, doc], groups: names);
    // 首版
    _revs.record(
        chainFile: File(revsFile(pid)), key: id, text: text, actor: actor);
    return id;
  }

  /// 改一篇已有资料。patch 语义：传 null 的字段不动。
  ///
  /// 正文变了必须**重新分块** —— 否则检索还在用旧片段，改完反而搜不到新版内容。
  bool updateDoc(
    String pid,
    String kid, {
    String? title,
    String? text,
    String? kind,
    String? scope,
    String? scopeRef,
    String? group,
    List<String>? tags,
    bool? always,
  }) {
    final docs = [...listDocs(pid)];
    final i = docs.indexWhere((d) => d.id == kid);
    if (i < 0) return false;
    final d = docs[i];

    if (title != null && title.trim().isNotEmpty) d.title = title.trim();
    if (kind != null && kind.isNotEmpty) d.kind = kind;
    if (scope != null && scope.isNotEmpty) d.scope = scope;
    if (scopeRef != null) d.scopeRef = scopeRef;
    if (group != null) d.group = group.trim();
    if (tags != null) d.tags = tags;
    if (always != null) d.always = always;

    if (text != null) {
      final body = text.trim();
      final f = File(textFile(pid, kid))..parent.createSync(recursive: true);
      f.writeAsStringSync(body, flush: true);
      d.chars = body.replaceAll(RegExp(r'\s'), '').length;
      d.chunks = chunkText(kid, d.title, body).length;
      d.hash = _shortHash(body);
      // 记一版。内容没变时 `record` 自己会跳过，不会产生空版本。
      _revs.record(
          chainFile: File(revsFile(pid)), key: kid, text: body, actor: actor);
    }
    d.updated = DateTime.now().millisecondsSinceEpoch / 1000.0;
    // 分组名要同时保证在名单里，否则界面上有文档却"没有这个组"
    final names = [...groupList(pid)];
    if (d.group.isNotEmpty && !names.contains(d.group)) names.add(d.group);
    _saveDocs(pid, docs, groups: names);
    return true;
  }

  bool removeDoc(String pid, String kid) {
    final docs = listDocs(pid);
    final before = docs.length;
    docs.removeWhere((d) => d.id == kid);
    if (docs.length == before) return false;
    try {
      File(textFile(pid, kid)).deleteSync();
    } on FileSystemException {
      // 正文没了也能重建，不挡删索引
    }
    _saveDocs(pid, docs);
    // 墓碑：正文文件删了，但版本链里留一条 —— 删错了要能捞回来
    _revs.record(
        chainFile: File(revsFile(pid)),
        key: kid,
        text: '',
        actor: actor,
        tomb: true);
    return true;
  }

  // ---- 版本 ----

  /// 这份资料的版本链（新的在前）。界面「历史」直接渲染它。
  List<RevEntry> history(String pid, String kid) {
    final list = _revs.history(File(revsFile(pid)), kid);
    return list.reversed.toList();
  }

  /// 某个版本的历史正文。跨项目通用，版本号本身就是内容地址。
  String? revisionText(String rev) => _revs.read(rev);

  /// 共享开关：只改私有 index 里的标记，**不复制正文**。
  /// 全局库那边是引用读取，所以这里改完立刻生效。
  bool setShared(String pid, String kid, bool shared) {
    final docs = [...listDocs(pid)];
    final i = docs.indexWhere((d) => d.id == kid);
    if (i < 0) return false;
    docs[i].shared = shared;
    _saveDocs(pid, docs);
    return true;
  }

  /// 回退到某一版。走 `updateDoc` 以保证字数/块数/hash 全部重算；
  /// 恢复本身也会追加一条新版本（历史只增不改，恢复可以再反悔）。
  bool restore(String pid, String kid, String rev) {
    final text = _revs.read(rev);
    if (text == null) return false;
    return updateDoc(pid, kid, text: text);
  }

  /// 检索。返回按相关度排序的片段。
  ///
  /// **会连全局共享库一起查**（`withGlobal` 默认开）。三路结果分数量纲不同，
  /// 所以各自按"本索引最高分"归一化再乘权重 —— 直接比原始 BM25 分数的话，
  /// 全局库的 idf 分布会把本项目结果挤掉。
  ///
  /// 权重：本项目 1.0 / 全局 0.88。全局再低就会"明明共享了还是查不到"。
  List<Hit> search(String pid, String query,
      {int limit = 6, bool withGlobal = true}) {
    final q = query.trim();
    if (q.isEmpty) return const [];

    final hits = <Hit>[
      ..._searchOne(_ensureIndex(pid), q, limit: limit, weight: 1.0),
    ];

    if (withGlobal) {
      final g = _ensureGlobalIndex();
      if (g != null) {
        hits.addAll(_searchOne(g, q,
            limit: limit, weight: 0.88,
            // 本项目自己共享出去的那几条，内容已经在上面那一份里了，
            // 再把全局那份加进来就是同一段文字出现两次。
            skipProject: pid));
      }
    }

    hits.sort((a, b) => b.score.compareTo(a.score));
    return hits.take(limit).toList();
  }

  /// 在单个索引里打分并归一化。`Hit.source` 由 chunk 自带（`project`/`global`）。
  List<Hit> _searchOne(_Index index, String query,
      {required int limit, required double weight, String? skipProject}) {
    if (index.chunks.isEmpty) return const [];
    final terms = tokenize(query).toSet();
    final scores = <int, double>{};
    for (final term in terms) {
      final posting = index.postings[term];
      if (posting == null) continue;
      final idf = index.idf(term);
      posting.forEach((i, tf) {
        final dl = index.lengthOf(i);
        final norm = tf + _k1 * (1 - _b + _b * dl / index.avgdl);
        scores[i] = (scores[i] ?? 0) + idf * tf * (_k1 + 1) / norm;
      });
    }
    if (scores.isEmpty) return const [];

    final maxScore = scores.values.reduce((a, b) => a > b ? a : b);
    final ranked = scores.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final out = <Hit>[];
    for (final e in ranked) {
      if (out.length >= limit) break;
      final c = index.chunks[e.key];
      if (skipProject != null && c.project == skipProject) continue;
      out.add(Hit(
        docId: c.docId,
        title: c.title,
        heading: c.heading,
        text: c.text,
        score: double.parse((e.value / maxScore * weight).toStringAsFixed(4)),
        source: c.source,
        project: c.project,
      ));
    }
    return out;
  }

  /// 全局库的检索索引。按内容指纹缓存：全局资料变动不频繁，
  /// 每次检索都重新读一遍盘 + 分词是纯浪费。
  _Index? _ensureGlobalIndex() {
    List<({String id, String title, String project, String text})> docs;
    try {
      docs = GlobalKnowledge(store).readable();
    } catch (_) {
      return null;
    }
    if (docs.isEmpty) return null;

    final key = docs
        .map((d) => '${d.id}:${d.text.length}:${d.text.hashCode}')
        .join('|');
    if (_gIndex != null && key == _gKey) return _gIndex;

    final chunks = <Chunk>[];
    for (final d in docs) {
      // 引用型 id 形如 `~pid/kid`：标题带上来源项目，否则界面分不清是谁书里的
      final title = d.project.isEmpty ? d.title : '${d.title}（${d.project}）';
      for (final c in chunkText(d.id, title, d.text)) {
        chunks.add(Chunk(
          docId: c.docId,
          title: c.title,
          idx: c.idx,
          heading: c.heading,
          text: c.text,
          source: 'global',
          project: d.project,
        ));
      }
    }
    if (chunks.isEmpty) return null;

    final postings = <String, Map<int, int>>{};
    final df = <String, int>{};
    var totalLen = 0;
    for (var i = 0; i < chunks.length; i++) {
      final terms = tokenize(chunks[i].text);
      totalLen += terms.length;
      final seen = <String>{};
      for (final t in terms) {
        postings.putIfAbsent(t, () => {});
        postings[t]![i] = (postings[t]![i] ?? 0) + 1;
        seen.add(t);
      }
      for (final t in seen) {
        df[t] = (df[t] ?? 0) + 1;
      }
    }
    final idx = _Index(
        chunks, postings, df, chunks.isEmpty ? 1 : totalLen / chunks.length);
    _gIndex = idx;
    _gKey = key;
    return idx;
  }

  /// `always` 的文档：每次写作都注入（硬设定）。
  List<KDoc> alwaysDocs(String pid) =>
      [for (final d in listDocs(pid)) if (d.enabled && d.always) d];

  _Index _ensureIndex(String pid) {
    final docs = listDocs(pid).where((d) => d.enabled).toList();
    final key = docs.map((d) => '${d.id}:${d.updated}:${d.chunks}').join('|');
    if (_index != null && key == _indexKey) return _index!;

    final chunks = <Chunk>[];
    for (final d in docs) {
      final text = readText(pid, d.id);
      if (text.trim().isEmpty) continue;
      chunks.addAll(chunkText(d.id, d.title, text));
    }
    final postings = <String, Map<int, int>>{};
    final df = <String, int>{};
    var totalLen = 0;
    for (var i = 0; i < chunks.length; i++) {
      final terms = tokenize(chunks[i].text);
      totalLen += terms.length;
      final seen = <String>{};
      for (final t in terms) {
        postings.putIfAbsent(t, () => {});
        postings[t]![i] = (postings[t]![i] ?? 0) + 1;
        seen.add(t);
      }
      for (final t in seen) {
        df[t] = (df[t] ?? 0) + 1;
      }
    }
    final idx = _Index(chunks, postings, df,
        chunks.isEmpty ? 1 : totalLen / chunks.length);
    _index = idx;
    _indexKey = key;
    return idx;
  }

  static String _shortHash(String text) {
    var h = 0;
    for (final code in text.codeUnits) {
      h = (h * 31 + code) & 0x7fffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }
}

/// 把检索结果拼成给模型的一段话（带出处）。
String formatHits(List<Hit> hits) => hits
    .map((h) => '〔${h.label}〕${h.text.replaceAll(RegExp(r'\n+'), ' ')}')
    .join('\n---\n');
