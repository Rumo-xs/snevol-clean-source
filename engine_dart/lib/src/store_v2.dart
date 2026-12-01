part of 'store.dart';

/// v2 存储：把「一本书 = 一个巨大的 project.json」拆成
///
/// ```
/// book.json            元信息 + 卷 + 伏笔 + 章节索引（< 10KB，改它很便宜）
/// chapters/chNNN.md    正文（本来就在外面）
/// memory/facts.jsonl   事实，只追加，一行一条
/// memory/states.jsonl  角色状态，只追加
/// chat/turns.jsonl     会话，只追加
/// ```
///
/// 为什么值得拆：
/// - **写放大**：v1 每次保存都要重写整本书的 JSON（3000 条事实 = 986KB / 24ms）；
///   v2 写一章只动 book.json 的一行 + 一个 md。
/// - **争锁**：后台回落写事实、用户保存写正文，v1 里抢同一个文件，只能靠一把大锁；
///   v2 物理上不共享文件。
/// - **增长**：事实/状态是只增的流水，天然适合日志；需要时 compaction 一把。
///
/// 代价：读要合并多层 → 先用"全量载入内存"实现（与 v1 同形状，调用方无感），
/// 等真有大书再谈懒加载。
class ProjectStoreV2 extends ProjectStore implements StoreApi {
  ProjectStoreV2(super.root);

  static const String bookFile = 'book.json';
  static const int formatVersion = 2;

  /// 日志超过这么多行就 compact 一次（去重，保留最后一条）。
  static const int compactLines = 400;

  String _bookPath(String pid) => joinPath([root, pid, bookFile]);

  String _factsPath(String pid) => joinPath([root, pid, 'memory', 'facts.jsonl']);

  String _statesPath(String pid) => joinPath([root, pid, 'memory', 'states.jsonl']);

  // ---------------------------------------------------------------- 读

  @override
  Project? get(String pid) {
    if (!validPid(pid)) return null;
    final book = File(_bookPath(pid));
    if (!book.existsSync()) {
      // 懒升级：老库（v1 的 project.json）第一次被读到时顺手转成 v2。
      // 这样用户不需要先跑迁移命令，也不会出现「升级前打不开书」的空窗。
      final legacy = super.get(pid);
      if (legacy == null) return null;
      _upgrade(pid, legacy);
      return legacy;
    }
    final data = readJson(book);
    if (data is! Map) return null;
    final map = data.map((k, v) => MapEntry('$k', v));
    final project = Project.fromJson(map);
    // 事实/状态/会话不在 book.json 里，从日志补回来
    project.facts
      ..clear()
      ..addAll(_readLog(pid, 'facts').map((m) => Fact.fromJson(m)));
    project.states
      ..clear()
      ..addAll(_readLog(pid, 'states').map((m) => CharState.fromJson(m)));
    return project;
  }

  /// 把一本 v1 的书就地升级成 v2（幂等：调用前已确认没有 book.json）。
  void _upgrade(String pid, Project project) {
    save(project);
    if (project.facts.isNotEmpty) appendFacts(pid, project.facts);
    if (project.states.isNotEmpty) appendStates(pid, project.states);
    _migrateChat(Directory(joinPath([root, pid])));
    final old = File(joinPath([root, pid, 'project.json']));
    if (old.existsSync()) {
      try {
        old.renameSync(joinPath([root, pid, 'project.json.v1.bak']));
      } on FileSystemException {
        // 改名失败也留着；book.json 已经写了，下次不会重复升级
      }
    }
  }

  List<Map<String, Object?>> _readLog(String pid, String kind) {
    final file = File(kind == 'facts' ? _factsPath(pid) : _statesPath(pid));
    if (!file.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final line in readText(file).split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      try {
        final v = jsonDecode(t);
        if (v is Map) out.add(v.map((k, x) => MapEntry('$k', x)));
      } on FormatException {
        // 半行（写到一半断电）跳过，不能让整本书读不出来
        continue;
      }
    }
    return out;
  }

  @override
  List<Project> listProjects() {
    final dir = Directory(root);
    if (!dir.existsSync()) return const [];
    final out = <Project>[];
    final entries = dir.listSync(followLinks: false).whereType<Directory>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final d in entries) {
      // 老书只有 project.json（v1）。这里必须认它，否则 v2 一上线，
      // 用户之前的书在界面上**整批消失**（get() 本来就有懒升级，
      // 但列表这关卡住，升级代码永远轮不到执行）。
      final hasV2 = File(joinPath([d.path, bookFile])).existsSync();
      final hasV1 = File(joinPath([d.path, 'project.json'])).existsSync();
      if (!hasV2 && !hasV1) continue;
      final pid = d.path.replaceAll('\\', '/').split('/').last;
      final p = get(pid);
      if (p != null) out.add(p);
    }
    out.sort((a, b) {
      final av = a.updated != 0 ? a.updated : a.created;
      final bv = b.updated != 0 ? b.updated : b.created;
      return bv.compareTo(av);
    });
    return out;
  }

  // ---------------------------------------------------------------- 写

  /// 只写 book.json：**事实/状态不在这里落盘**，它们各有自己的日志。
  ///
  /// 这一步是 v2 的核心取舍：`save()` 不再"保存整本书"，只保存"书的结构"。
  /// 谁改的事实，谁就得调 `appendFacts` —— 这是刻意的，因为改事实的只有回落那一路。
  @override
  int save(Project project) {
    final dir = ensureRoot(project.id);
    project.updated = _nowV2();
    final json = _bookJson(project);
    // `doc_format` 是书级属性，但 Project 模型里没有这个字段 —— 每次 save 都会
    // 整份重写 book.json，不显式搬过来就会丢：新书一旦保存就退回 Markdown。
    // 探针实测确认过这个丢失（book.json 里 doc_format 凭空消失）。
    final fmt = _docFormat[project.id] ?? _readDocFormat(project.id);
    if (fmt.isNotEmpty) json['doc_format'] = fmt;
    final payload = writeJson(json);
    _writeAndFlush(File(joinPath([dir.path, bookFile])), utf8.encode(payload));
    return utf8.encode(payload).length;
  }

  /// 只读磁盘上的 doc_format（供 save 保留用）。
  String _readDocFormat(String pid) {
    for (final name in const [bookFile, 'project.json']) {
      final f = File(joinPath([root, pid, name]));
      if (!f.existsSync()) continue;
      try {
        final data = readJson(f);
        if (data is Map) return '${data['doc_format'] ?? ''}';
      } catch (_) {
        return '';
      }
      return '';
    }
    return '';
  }

  Map<String, Object?> _bookJson(Project p) {
    final json = p.toJson();
    // 事实/状态/会话迁移到日志，不再进 book.json
    json.remove('facts');
    json.remove('states');
    return {'version': formatVersion, ...json};
  }

  @override
  Project create(String title, {String premise = '', String genre = ''}) {
    final base = slugify(title);
    Directory(joinPath([root, base])).parent.createSync(recursive: true);
    var n = 1;
    late Directory dir;
    late String pid;
    while (true) {
      pid = n == 1 ? base : '$base-$n';
      dir = Directory(joinPath([root, pid]));
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
        break;
      }
      n++;
      if (n > 999) throw StateError('同名项目过多：$base');
    }
    final now = _nowV2();
    final project = Project(
      id: pid,
      title: title.isEmpty ? pid : title,
      premise: premise,
      genre: genre,
      created: now,
      updated: now,
      volumes: [Volume(index: 1, title: '第一卷')],
    );
    save(project);
    Directory(joinPath([dir.path, 'chapters'])).createSync(recursive: true);
    Directory(joinPath([dir.path, 'memory'])).createSync(recursive: true);
    _markDocFormat(pid);
    // 固有知识库：建组 + 两篇常驻文档 + 预装十套题材规范（全部默认停用）。
    // 失败不阻断建书 —— 一本没带资料的书还能写，建不出来的书最糟。
    try {
      BuiltinKit(this).ensure(pid);
    } catch (_) {}
    return project;
  }

  /// 新建的书一律用 XML 正文。
  ///
  /// **只在这个时机写标记**，不能在通用 `save()` 里写 —— 否则老书随便保存一次
  /// 就被"升级"，它已有的 `.md` 正文会被当成新格式去写回，等于就地改造用户数据。
  void _markDocFormat(String pid) {
    // 先定内存判定：本次会话里这本书就是 XML 书。
    // 写盘失败也不会让它在本次会话写错扩展名（下次启动会退回 md，仍是正确内容）。
    _docFormat[pid] = 'xml';
    final f = File(joinPath([root, pid, bookFile]));
    if (!f.existsSync()) return;
    try {
      final data = readJson(f);
      if (data is! Map) return;
      final next = data.map((k, v) => MapEntry('$k', v))..['doc_format'] = 'xml';
      _writeAndFlush(f, utf8.encode(writeJson(next)));
    } catch (_) {
      // 磁盘没写上：save() 会从 _docFormat 再补一次，见上面的注释
    }
  }

  @override
  void repairIds() {
    final dir = Directory(root);
    if (!dir.existsSync()) return;
    for (final d in dir.listSync(followLinks: false).whereType<Directory>()) {
      final pid = d.path.replaceAll('\\', '/').split('/').last;
      if (!validPid(pid)) continue;
      final book = File(joinPath([d.path, bookFile]));
      if (!book.existsSync()) continue;
      final data = readJson(book);
      if (data is! Map || '${data['id']}' == pid) continue;
      final fixed = data.map((k, v) => MapEntry('$k', v));
      fixed['id'] = pid;
      _writeAndFlush(book, utf8.encode(writeJson(fixed)));
    }
  }

  // ---------------------------------------------------------------- 日志追加

  /// 追加事实。同一 (key, chapter) 后写的覆盖先写的（compact 时去重）。
  void appendFacts(String pid, Iterable<Fact> facts) =>
      _appendLines(pid, 'facts', facts.map((f) => f.toJson()));

  void appendStates(String pid, Iterable<CharState> states) =>
      _appendLines(pid, 'states', states.map((s) => s.toJson()));

  void _appendLines(String pid, String kind, Iterable<Map<String, Object?>> rows) {
    final path = kind == 'facts' ? _factsPath(pid) : _statesPath(pid);
    final file = File(path)..parent.createSync(recursive: true);
    final buf = StringBuffer();
    for (final row in rows) {
      // JSONL 一行一条：用紧凑编码，别把缩进带进日志里
      buf.writeln(jsonEncode(row));
    }
    if (buf.isEmpty) return;
    final raf = file.openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(utf8.encode(buf.toString()));
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
    _maybeCompact(pid, kind);
  }

  /// 日志超过阈值就重写一份去重后的（保留每个 key 的最后一条）。
  /// 写临时文件再替换，和 book.json 同一套原子性。
  void _maybeCompact(String pid, String kind) {
    final path = kind == 'facts' ? _factsPath(pid) : _statesPath(pid);
    final file = File(path);
    if (!file.existsSync()) return;
    final raw = readText(file);
    final lines = raw.split('\n').where((l) => l.trim().isNotEmpty).toList();
    if (lines.length < compactLines) return;

    final kept = <String, String>{};      // key → 最后一行
    for (final line in lines) {
      try {
        final v = jsonDecode(line);
        if (v is! Map) continue;
        final key = kind == 'facts'
            ? '${v['key']}\u0000${v['chapter'] ?? ''}'
            : '${v['character']}\u0000${v['chapter'] ?? ''}';
        kept[key] = line;                  // 后写覆盖先写
      } on FormatException {
        continue;                          // 半行直接丢
      }
    }
    final tmp = File('$path.compact');
    _writeAndFlush(tmp, utf8.encode('${kept.values.join('\n')}\n'));
    _replace(tmp, file);
  }

  // ---------------------------------------------------------------- 删除级联
  //
  // v1 的 deleteChapter 只把它从内存列表里摘掉再 save —— 在 v2 里 save 不写事实，
  // 于是"删了章节，它的事实还躺在日志里"，重开这本书全回来了（幽灵记忆）。
  // 所以这里必须显式重写日志。
  @override
  bool deleteChapter(String pid, String cid) {
    final ok = super.deleteChapter(pid, cid);
    if (!ok) return false;
    _dropLogFor(pid, 'facts', cid);
    _dropLogFor(pid, 'states', cid);
    return true;
  }

  void _dropLogFor(String pid, String kind, String cid) {
    final path = kind == 'facts' ? _factsPath(pid) : _statesPath(pid);
    final file = File(path);
    if (!file.existsSync()) return;
    final kept = <String>[];
    for (final line in readText(file).split('\n')) {
      if (line.trim().isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is Map && '${v['chapter']}' == cid) continue;
        kept.add(line);
      } on FormatException {
        continue;                         // 半行丢掉
      }
    }
    _writeAndFlush(file, utf8.encode(kept.isEmpty ? '' : '${kept.join('\n')}\n'));
  }

  // ---------------------------------------------------------------- v1 → v2

  /// 把 v1 的书目录升级成 v2。幂等：已经有 book.json 就跳过。
  ///
  /// 保守做法：`project.json` 改名成 `project.json.v1.bak` 留着，
  /// **不是删掉**。Python 版之后读不到这本书（文件没了），这是刻意的 ——
  /// 让它显式失败，好过它读到一份过期数据还以为是对的。
  int migrateFromV1(ProjectStore v1) {
    final dir = Directory(v1.root);
    if (!dir.existsSync()) return 0;
    var count = 0;
    for (final d in dir.listSync(followLinks: false).whereType<Directory>()) {
      final pid = d.path.replaceAll('\\', '/').split('/').last;
      if (!validPid(pid)) continue;
      if (File(joinPath([d.path, bookFile])).existsSync()) continue;   // 已升级
      if (!File(joinPath([d.path, 'project.json'])).existsSync()) continue;
      final project = v1.get(pid);
      if (project == null) continue;

      save(project);
      if (project.facts.isNotEmpty) appendFacts(pid, project.facts);
      if (project.states.isNotEmpty) appendStates(pid, project.states);
      _migrateChat(d);

      final old = File(joinPath([d.path, 'project.json']));
      try {
        old.renameSync(joinPath([d.path, 'project.json.v1.bak']));
      } on FileSystemException {
        // 改名失败就留着；上面已经写过 book.json，下次会跳过
      }
      count++;
    }
    return count;
  }

  void _migrateChat(Directory bookDir) {
    final src = File(joinPath([bookDir.path, 'chat', 'session.json']));
    if (!src.existsSync()) return;
    final doc = readJson(src);
    if (doc is! Map) return;
    final turns = (doc['turns'] as List?) ?? const [];
    final out = File(joinPath([bookDir.path, 'chat', 'turns.jsonl']));
    out.parent.createSync(recursive: true);
    final buf = StringBuffer();
    for (final t in turns) {
      if (t is Map) buf.writeln(jsonEncode(t));
    }
    _writeAndFlush(out, utf8.encode(buf.toString()));
    try {
      src.renameSync(joinPath([bookDir.path, 'chat', 'session.json.v1.bak']));
    } on FileSystemException {
      // 同上
    }
  }
}

double _nowV2() => DateTime.now().millisecondsSinceEpoch / 1000.0;
