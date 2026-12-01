/// 小说项目存储：一书一目录。对位 Python `project/store.py`。
///
/// 五条被线上事故逼出来的规矩，一条都不能省：
/// 1. **原子写**：先写临时文件再替换，读端永远看到完整 JSON；
/// 2. **临时文件名唯一**：带 pid + 微秒，别用固定的 `.tmp`（并发会互相覆盖）；
/// 3. **落盘前 flush**：只保证「替换是原子的」不够，断电后可能拿到长度对、内容全 0 的文件；
/// 4. **留一份 `.bak`**：同步盘/断电把 project.json 写坏时，这是唯一的活路；
/// 5. **先校验再动文件**：章节不存在时要先报错，不能先写正文再发现没这个章节，
///    否则磁盘上会留一个「目录里没有、文件在」的孤儿，之后被当正文读出来。
library;

import 'builtin.dart';
import 'doc_xml.dart';
import 'dart:convert';
import 'dart:io';

import 'ids.dart';
import 'json_writer.dart';
import 'models.dart';
import 'paths.dart';
import 'sha1.dart';
import 'store_api.dart';
import 'textio.dart';

part 'store_v2.dart';

const int maxChapterBytes = 8 * 1024 * 1024;
const String historyDir = '.history';
const int maxSnapshots = 12;
const String backupName = 'project.json.bak';

class ProjectStore implements StoreApi {
  ProjectStore(this.root);

  /// 小说库根目录（绝对路径或相对路径都行）。
  @override
  final String root;

  static ProjectStore? _default;

  /// 默认实例：跟着 `Paths.projects` 走（环境变量改了会重新建）。
  static ProjectStore get instance => _default ??= ProjectStore(Paths.projects);

  /// 测试用：换根目录（同进程里可以反复换）。
  static void useRoot(String root) => _default = ProjectStore(root);

  // ---------------------------------------------------------------- 路径

  Directory _rootDir(String pid) {
    if (!validPid(pid)) throw ArgumentError('非法的项目 id: $pid');
    return Directory(joinPath([root, pid]));
  }

  Directory ensureRoot(String pid) {
    final dir = _rootDir(pid);
    Directory(joinPath([dir.path, 'chapters'])).createSync(recursive: true);
    return dir;
  }

  /// 这本书的正文格式：`md`（老书）或 `xml`（新建的书）。
  ///
  /// **老书没有 doc_format 字段 → 一律 md**，读写行为与以前逐字节一致；
  /// 只有 `ProjectStoreV2.create()` 建出来的书才带 `xml`。
  /// 这条规则是整个兼容方案的支点：判错的代价是把 `.md` 当 XML 解析、正文变空。
  final Map<String, String> _docFormat = {};

  String docFormatOf(String pid) {
    final hit = _docFormat[pid];
    if (hit != null) return hit;
    var fmt = 'md';
    for (final name in const ['book.json', 'project.json']) {
      final f = File(joinPath([root, pid, name]));
      if (!f.existsSync()) continue;
      try {
        final data = readJson(f);
        if (data is Map) {
          final v = '${data['doc_format'] ?? ''}'.trim();
          if (v.isNotEmpty) fmt = v;
        }
      } catch (_) {
        // meta 坏了就当老书：宁可少转格式，不能把正文读空
      }
      break;
    }
    _docFormat[pid] = fmt;
    return fmt;
  }

  File chapterFile(String pid, String cid) {
    if (!RegExp(r'^ch\d{3,}$').hasMatch(cid)) {
      throw ArgumentError('非法的章节 id: $cid');
    }
    final dir = joinPath([root, pid, 'chapters']);
    final xml = File(joinPath([dir, '$cid.xml']));
    // 已经存在 .xml 就认它：即使格式标记丢了，也不会把 XML 当 md 读
    if (xml.existsSync()) return xml;
    if (docFormatOf(pid) == 'xml') return xml;
    return File(joinPath([dir, '$cid.md']));
  }

  Directory historyDirOf(String pid, String cid) =>
      Directory(joinPath([root, pid, historyDir, cid]));

  String _metaPath(String pid) => joinPath([root, pid, 'project.json']);

  // ---------------------------------------------------------------- 读写

  /// 读项目。并发替换窗口里偶发读不到，重试几次而不是直接判「不存在」。
  Project? get(String pid) {
    if (!validPid(pid)) return null;
    final file = File(_metaPath(pid));
    for (var attempt = 0; attempt < 4; attempt++) {
      if (!file.existsSync()) {
        if (attempt == 3) return null;
        sleep(const Duration(milliseconds: 10));
        continue;
      }
      try {
        final data = readJson(file);
        if (data is! Map) return null;
        return Project.fromJson(data.map((k, v) => MapEntry('$k', v)));
      } catch (_) {
        sleep(const Duration(milliseconds: 10));
      }
    }
    return null;
  }

  /// 原子写。返回落盘后的字节数（测试用）。
  int save(Project project) {
    final dir = ensureRoot(project.id);
    project.updated = _now();
    // 不带结尾换行：pydantic 的 model_dump_json 也不带，多一个字节就不是「同一份盘上状态」。
    final payload = writeJson(project.toJson());
    final target = File(joinPath([dir.path, 'project.json']));
    // 临时名要唯一：同一进程两路并发（后台回落 / 用户保存）也不能撞。
    final tmp = File(
      joinPath([dir.path, '.project.json.$pid-${DateTime.now().microsecondsSinceEpoch}.tmp']),
    );
    _writeAndFlush(tmp, utf8.encode(payload));
    _replace(tmp, target);
    try {
      _writeAndFlush(
        File(joinPath([dir.path, '.$backupName.$pid.tmp'])),
        target.readAsBytesSync(),
      );
      _replace(File(joinPath([dir.path, '.$backupName.$pid.tmp'])),
          File(joinPath([dir.path, backupName])));
    } on FileSystemException {
      // 备份失败不影响主文件已经写成功
    }
    return utf8.encode(payload).length;
  }

  /// 用「写 + flush + 替换」把内容落到目标文件。
  void _writeAndFlush(File file, List<int> bytes) {
    final raf = file.openSync(mode: FileMode.write);
    try {
      raf.writeFromSync(bytes);
      // Dart 没有裸 fsync API；RandomAccessFile.flushSync 是 VM 里唯一能要求
      // 「内容离开页缓存」的入口（Windows 上走 FlushFileBuffers）。
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  /// 覆盖式改名。Windows 的 rename 不覆盖已存在文件，所以先试原子改名，
  /// 失败再退到「删目标 + 改名」——这一步有一瞬间的窗口，但只在 Windows 上发生。
  void _replace(File from, File to) {
    try {
      from.renameSync(to.path);
      return;
    } on FileSystemException {
      if (!to.existsSync()) rethrow;
    }
    try {
      to.deleteSync();
    } on FileSystemException {
      // 目标删不掉（被杀软占着）就重试几次，和 Python 版一样
    }
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        from.renameSync(to.path);
        return;
      } on FileSystemException {
        sleep(Duration(milliseconds: 50 * (attempt + 1)));
      }
    }
    if (from.existsSync()) from.deleteSync();
    throw FileSystemException('替换失败（目标被占用）', to.path);
  }

  // ---------------------------------------------------------------- 建书 / 列表

  /// 建书。目录是唯一真源，占名字要「存在就顺延」。
  ///
  /// ⚠️ Dart 的 `Directory.createSync()` 在目录已存在时**不抛异常**（只是什么也不做），
  /// 这点和 Python 的 `mkdir(exist_ok=False)` 不一样 —— 照抄会静默覆盖同名书。
  /// 所以这里显式判存在再建；引擎是单 isolate 单进程，中间没有 await，不会被插队。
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
    final now = _now();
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
    try {
      BuiltinKit(this).ensure(pid);
    } catch (_) {}
    return project;
  }

  List<Project> listProjects() {
    final dir = Directory(root);
    if (!dir.existsSync()) return const [];
    final out = <Project>[];
    final entries = dir.listSync(followLinks: false).whereType<Directory>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final d in entries) {
      if (!File(joinPath([d.path, 'project.json'])).existsSync()) continue;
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

  /// 目录名才是 id。project.json 里的 id 是历史遗留（迁移时按书名改了目录名），
  /// 不改就会出现「列表里有、点进去 404」。
  void repairIds() {
    final dir = Directory(root);
    if (!dir.existsSync()) return;
    for (final d in dir.listSync(followLinks: false).whereType<Directory>()) {
      final pid = d.path.replaceAll('\\', '/').split('/').last;
      if (!validPid(pid)) continue;
      final meta = File(joinPath([d.path, 'project.json']));
      if (!meta.existsSync()) continue;
      final data = readJson(meta);
      if (data is! Map || _asString(data['id']) == pid) continue;
      final fixed = data.map((k, v) => MapEntry('$k', v));
      fixed['id'] = pid;
      _writeAndFlush(meta, utf8.encode(writeJson(fixed)));
    }
  }

  // ---------------------------------------------------------------- 章节

  Chapter addChapter(String pid, String title, {int volume = 1}) {
    final project = get(pid);
    if (project == null) throw StateError('项目不存在：$pid');
    final clean = title.trim();
    if (clean.isNotEmpty) {
      for (final existing in project.chapters) {
        if (existing.title == clean) {
          throw ArgumentError('同名章节已存在：$clean（${existing.id}）');
        }
      }
    }
    var order = project.chapters.length + 1;
    var cid = 'ch${order.toString().padLeft(3, '0')}';
    while (project.chapter(cid) != null) {
      order++;
      cid = 'ch${order.toString().padLeft(3, '0')}';
    }
    final ch = Chapter(
      id: cid,
      title: title.isEmpty ? '第 $order 章' : title,
      order: order,
      volume: volume,
      updated: _now(),
    );
    project.chapters.add(ch);
    save(project);
    chapterFile(pid, cid).writeAsStringSync('');
    return ch;
  }

  String readChapter(String pid, String cid) {
    final file = chapterFile(pid, cid);
    if (!file.existsSync()) return '';
    try {
      final raw = decodeBytes(file.readAsBytesSync()).text;
      // 编辑器吃的是**标记文本**，不是标签：.xml 读出来要投影成 Markdown。
      // 这样老书与新书在界面上的编辑体验完全一致，一行 UI 都不用改。
      if (file.path.endsWith('.xml') && looksLikeDocXml(raw)) {
        return xmlToMd(raw);
      }
      return raw;
    } on FileSystemException {
      return '';
    }
  }

  /// 写正文：内容变了先留快照，再落盘，最后回写字数与指纹。
  Chapter writeChapter(String pid, String cid, String text) {
    final project = get(pid);
    if (project == null) throw StateError('项目不存在：$pid');
    final bytes = utf8.encode(text);
    if (bytes.length > maxChapterBytes) {
      throw ArgumentError('章节超出大小限制');
    }
    // 顺序要紧：先确认章节存在，再动文件（否则留孤儿 md）
    final ch = project.chapter(cid);
    if (ch == null) throw StateError('章节不存在：$cid');

    final file = chapterFile(pid, cid);
    file.parent.createSync(recursive: true);
    if (file.existsSync()) {
      final old = readChapter(pid, cid);
      if (old.trim().isNotEmpty && old != text) snapshot(pid, cid);
    }
    // 新格式落盘成 XML；编辑器交进来的仍然是 Markdown 标记文本。
    // 字数与指纹都按 Markdown 算，保证「写进去再读出来」是同一个值。
    final payload = file.path.endsWith('.xml') ? mdToXml(text) : text;
    file.writeAsStringSync(payload, flush: true);

    ch.words = countWords(text);
    ch.contentHash = contentHash(text);
    ch.updated = _now();
    save(project);
    return ch;
  }

  /// 删章：从目录摘掉、删正文，并把挂在这一章上的记忆一起清。
  ///
  /// 只摘目录会留下「幽灵记忆」：这一章抽出的事实/状态还在，
  /// 下一次装配上下文时照旧被当成已确立事实喂进去。
  bool deleteChapter(String pid, String cid) {
    final project = get(pid);
    if (project == null) throw StateError('项目不存在：$pid');
    if (project.chapter(cid) == null) return false;
    project.chapters.removeWhere((c) => c.id == cid);
    project.facts.removeWhere((f) => f.chapter == cid);
    project.states.removeWhere((s) => s.chapter == cid);
    project.factsTried.removeWhere((x) => x == cid);
    save(project);
    try {
      final file = chapterFile(pid, cid);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // 删不掉不算失败
    }
    final snaps = historyDirOf(pid, cid);
    if (snaps.existsSync()) {
      for (final f in snaps.listSync().whereType<File>()) {
        try {
          f.deleteSync();
        } on FileSystemException {
          // 同上
        }
      }
      try {
        snaps.deleteSync();
      } on FileSystemException {
        // 目录里还有东西就留着
      }
    }
    return true;
  }

  /// 对整本书逐章应用一个变换。单章失败只跳过它，不中断整批
  /// （读着读着用户删了章，不该让前面已改好的白改）。
  Map<String, Object?> transformChapters(
      String pid, (String, int) Function(String text) fn) {
    final project = get(pid);
    if (project == null) throw StateError('项目不存在：$pid');
    var hits = 0;
    var touched = 0;
    final skipped = <String>[];
    for (final ch in [...project.chapters]) {
      final (newText, changed) = fn(readChapter(pid, ch.id));
      if (changed <= 0) continue;
      try {
        writeChapter(pid, ch.id, newText);
      } on StateError {
        skipped.add(ch.id);
        continue;
      }
      hits += changed;
      touched++;
    }
    return {'hits': hits, 'chapters': touched, 'skipped': skipped};
  }

  /// v1 是单文件格式，没有记忆日志。回落只在 v2 上生效 ——
  /// 老库第一次被读时会自动升级成 v2，之后就走到 v2 的实现。
  @override
  void appendFacts(String pid, Iterable<Fact> facts) {}

  @override
  void appendStates(String pid, Iterable<CharState> states) {}

  void setSummary(String pid, String cid, String summary) {
    final project = get(pid);
    if (project == null) return;
    final ch = project.chapter(cid);
    if (ch == null) return;
    ch.summary = summary;
    save(project);
  }

  // ---------------------------------------------------------------- 快照

  /// 写前快照。覆盖正文不可逆，至少留一份能退回去的。返回时间戳，失败返回空串。
  String snapshot(String pid, String cid) {
    final file = chapterFile(pid, cid);
    if (!file.existsSync()) return '';
    final text = readChapter(pid, cid);
    if (text.trim().isEmpty) return '';

    final dir = historyDirOf(pid, cid)..createSync(recursive: true);
    // 毫秒也可能撞：连点保存时后一份会覆盖前一份，而用户以为有两个版本可回。
    final now = DateTime.now();
    String? stamp;
    for (var bump = 0; bump < 1000; bump++) {
      final at = now.add(Duration(milliseconds: bump));
      final cand = _stampOf(at);
      if (!File(joinPath([dir.path, '$cand.md'])).existsSync()) {
        stamp = cand;
        break;
      }
    }
    if (stamp == null) return '';
    File(joinPath([dir.path, '$stamp.md'])).writeAsStringSync(text, flush: true);

    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.md')).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    // Python 的 files[:-12] 在不足 12 份时是空列表；Dart 的 take 负数会抛，
    // 所以这里显式夹到 0。
    final drop = files.length - maxSnapshots;
    for (final old in files.take(drop > 0 ? drop : 0)) {
      try {
        old.deleteSync();
      } on FileSystemException {
        // 删不掉就留着，不阻断
      }
    }
    return stamp;
  }

  List<Map<String, Object?>> listSnapshots(String pid, String cid) {
    final dir = historyDirOf(pid, cid);
    if (!dir.existsSync()) return const [];
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.md')).toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    return [
      for (final f in files)
        {
          'stamp': f.path.replaceAll('\\', '/').split('/').last.replaceAll('.md', ''),
          'bytes': f.lengthSync(),
        },
    ];
  }

  /// 回滚到某个快照。当前内容会先被快照，回滚本身也可撤销。
  bool restore(String pid, String cid, String stamp) {
    if (!RegExp(r'^[0-9]{8}-[0-9]{6}-[0-9]{3}$').hasMatch(stamp)) {
      throw ArgumentError('非法的快照标识: $stamp');
    }
    final src = File(joinPath([historyDirOf(pid, cid).path, '$stamp.md']));
    if (!src.existsSync()) return false;
    snapshot(pid, cid);
    writeChapter(pid, cid, readText(src));
    return true;
  }

  // ---------------------------------------------------------------- 工具

  static double _now() => DateTime.now().millisecondsSinceEpoch / 1000.0;
}

/// 正文指纹：去掉所有空白后取 sha1 前 16 位（与 Python `content_hash` 一致）。
String contentHash(String text) {
  final norm = text.replaceAll(_spaceRe, '');
  return sha1Hex(utf8.encode(norm)).substring(0, 16);
}

/// 字数：非空白字符数（与 Python `len(re.sub(r"\s", "", text))` 一致）。
int countWords(String text) => text.replaceAll(_spaceRe, '').length;

final RegExp _spaceRe = RegExp(r'\s', unicode: true);

String _stampOf(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  final ymd = '${t.year}${two(t.month)}${two(t.day)}';
  final hms = '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  return '$ymd-$hms-${t.millisecond.toString().padLeft(3, '0')}';
}

String _asString(Object? v) => v is String ? v : '$v';
