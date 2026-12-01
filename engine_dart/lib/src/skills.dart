/// 技能包（SKILL.md + 附录文件）的安装、读取与开关。
///
/// 落盘结构与 Python 版一致，**技能是项目资产**（放在书目录里），不是应用配置：
/// ```
/// <书>/skills/index.json        元信息与开关
/// <书>/skills/<slug>/SKILL.md   原文件，不改写
/// <书>/skills/<slug>/reference/… 附录原样保留
/// ```
/// 这样整本书拷走时技能跟着走；同一个「文风规范」用在两本书上也能各开各关。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'ids.dart';
import 'json_writer.dart';
import 'store_api.dart';
import 'textio.dart' as textio;
import 'zip.dart';

class SkillError implements Exception {
  SkillError(this.message);

  final String message;

  @override
  String toString() => message;
}

class SkillMeta {
  SkillMeta({
    required this.slug,
    required this.name,
    this.description = '',
    this.whenToUse = '',
    this.version = '',
    this.license = '',
    this.enabled = true,
    this.autoLoad = false,
    this.files = 0,
    this.chars = 0,
    this.installedAt = 0,
    this.updatedAt = 0,
    this.source = '',
    this.hash = '',
    this.builtin = false,
  });

  final String slug;
  String name;
  String description;
  String whenToUse;
  String version;
  String license;
  bool enabled;
  bool autoLoad;
  int files;
  int chars;
  double installedAt;
  double updatedAt;
  String source;
  String hash;

  /// 随项目预装的题材规范（「固有知识库」里那十套），全部默认停用。
  bool builtin;

  String get brief {
    final first = description.split('\n').first;
    return first.length > 160 ? first.substring(0, 160) : first;
  }

  factory SkillMeta.fromJson(Map<String, Object?> j) => SkillMeta(
        slug: '${j['slug'] ?? ''}',
        name: '${j['name'] ?? ''}',
        description: '${j['description'] ?? ''}',
        whenToUse: '${j['when_to_use'] ?? ''}',
        version: '${j['version'] ?? ''}',
        license: '${j['license'] ?? ''}',
        enabled: j['enabled'] != false,
        autoLoad: j['auto_load'] == true,
        files: (j['files'] as num?)?.toInt() ?? 0,
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        installedAt: (j['installed_at'] as num?)?.toDouble() ?? 0,
        updatedAt: (j['updated_at'] as num?)?.toDouble() ?? 0,
        source: '${j['source'] ?? ''}',
        hash: '${j['hash'] ?? ''}',
        builtin: j['builtin'] == true,
      );

  /// 与 Python 版同一套字段名（两边都写 index.json，diff 才有意义）。
  Map<String, Object?> toJson() => {
        'slug': slug,
        'name': name,
        'description': description,
        'when_to_use': whenToUse,
        'version': version,
        'license': license,
        'enabled': enabled,
        'auto_load': autoLoad,
        'files': files,
        'chars': chars,
        'installed_at': installedAt,
        'updated_at': updatedAt,
        'source': source,
        'hash': hash,
        'builtin': builtin,
      };
}

/// 单个技能包最多这么多个（再多就不是「技能」而是代码库了）。
const int maxSkills = 60;

class SkillStore {
  SkillStore(this.store);

  final StoreApi store;

  String rootOf(String pid) {
    if (!validPid(pid)) throw SkillError('非法的项目 id: $pid');
    return '${store.root}/$pid/skills';
  }

  String dirOf(String pid, String slug) {
    if (!RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(slug)) {
      throw SkillError('非法的技能 id: $slug');
    }
    return '${rootOf(pid)}/$slug';
  }

  static String _trim(String s, int limit) {
    final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return one.length > limit ? '${one.substring(0, limit)}…' : one;
  }

  /// 注入到 system 的那段：**索引常驻**（模型才知道手上有哪些规范），
  /// 正文只展开标了「自动加载」的包，其余靠 read_skill 按需取。
  ///
  /// 与 Python 版 `skills/prompt.py::system_addon` 同义 —— 那一段在搬 Dart
  /// 的时候整个丢了，于是模型根本不知道有技能包，问它「能读到吗」只能答读不到。
  String systemAddon(String pid, {bool withBody = true, int budgetChars = 6000}) {
    final items = [
      for (final s in list(pid))
        if (s.enabled) s
    ];
    // 已装但没启用的题材规范：只报「有它、什么时候用」，几十字一条。
    // 光把规范装进项目没有用 —— 模型不知道它存在，就只会凭手感写。
    final dormant = [
      for (final s in list(pid))
        if (!s.enabled && s.builtin) s
    ];
    final dormantBlock = StringBuffer();
    if (dormant.isNotEmpty) {
      dormantBlock.writeln('【内置题材规范（已装，默认未启用）】');
      dormantBlock.writeln('动笔前按题材挑**一套**：read_skill(slug) 读它的'
          '「四、结构节奏」与「三、开局工程」。同时开两套会挤爆正文预算。\n'
          '写第一章 / 返修开头时，另读 `huangjin`（黄金一章·通用技法，可与题材规范并用，'
          '不必启用 —— 直接 read_skill 读全文即可）。');
      for (final s in dormant) {
        final hint = s.whenToUse.isNotEmpty ? s.whenToUse : s.brief;
        dormantBlock.writeln(
            '- ${s.slug}：${s.name}${hint.isEmpty ? '' : '（${_trim(hint, 90)}）'}');
      }
    }
    if (items.isEmpty) return dormantBlock.toString().trim();

    final buf = StringBuffer('【技能包】这本书配了下面这些写作方法论，写到相关场景就照着做：\n');
    for (final s in items) {
      buf.write('- ${s.slug}：${s.name}');
      if (s.whenToUse.isNotEmpty) buf.write('（用于：${s.whenToUse}）');
      if (s.autoLoad) buf.write('｜每次自动带上');
      buf.writeln();
    }
    if (dormantBlock.isNotEmpty) buf
      ..writeln()
      ..write(dormantBlock);
    if (!withBody) {
      buf.writeln('\n要读某一包的具体内容，调用 read_skill(slug)。');
      return buf.toString().trim();
    }

    var left = budgetChars;
    var expanded = 0;
    for (final s in items) {
      if (!s.autoLoad || left <= 0) continue;
      String text;
      try {
        text = readFile(pid, s.slug, 'SKILL.md');
      } catch (_) {
        continue;
      }
      final body = text.length > left ? text.substring(0, left) : text;
      left -= body.length;
      expanded++;
      buf.writeln('\n## ${s.name}（${s.slug}）\n$body');
    }
    if (expanded == 0) {
      buf.writeln('\n要读某一包的具体内容，调用 read_skill(slug)。');
    }
    return buf.toString().trim();
  }

  List<SkillMeta> list(String pid) {
    final f = File('${rootOf(pid)}/index.json');
    if (!f.existsSync()) return const [];
    final data = textio.readJson(f);
    if (data is! Map) return const [];
    return [
      for (final s in (data['skills'] as List?) ?? const [])
        if (s is Map) SkillMeta.fromJson(s.map((k, v) => MapEntry('$k', v))),
    ];
  }

  SkillMeta? get(String pid, String slug) {
    for (final s in list(pid)) {
      if (s.slug == slug) return s;
    }
    return null;
  }

  void _save(String pid, List<SkillMeta> skills) {
    final dir = Directory(rootOf(pid))..createSync(recursive: true);
    final payload = writeJson({
      'version': 1,
      'skills': [for (final s in skills) s.toJson()],
    });
    final file = File('${dir.path}/index.json');
    final tmp = File('${dir.path}/index.json.tmp')
      ..writeAsStringSync(payload, flush: true);
    try {
      tmp.renameSync(file.path);
    } on FileSystemException {
      file.writeAsStringSync(payload, flush: true);
    }
  }

  /// 安装：接受 zip 字节 / 单个 SKILL.md 文本 / 本地路径（zip、目录或 SKILL.md）。
  SkillMeta install({
    required String pid,
    Uint8List? zipBytes,
    String? markdown,
    String? path,
    bool autoLoad = false,
    bool builtin = false,
  }) {
    final files = <String, Uint8List>{};
    String source = '';

    if (zipBytes != null) {
      files.addAll(unzip(zipBytes));
      source = 'zip';
    } else if (path != null && path.trim().isNotEmpty) {
      final p = path.trim().replaceAll('"', '');
      final f = File(p);
      final d = Directory(p);
      if (f.existsSync() && p.toLowerCase().endsWith('.zip')) {
        files.addAll(unzip(f.readAsBytesSync()));
        source = p;
      } else if (d.existsSync()) {
        for (final e in d.listSync(recursive: true)) {
          if (e is! File) continue;
          final rel = e.path
              .replaceAll('\\', '/')
              .substring(d.path.replaceAll('\\', '/').length + 1);
          if (rel.split('/').any((s) => s == '__MACOSX' || s == '.git')) continue;
          files[rel] = e.readAsBytesSync();
        }
        source = p;
      } else if (f.existsSync() && p.toLowerCase().endsWith('skill.md')) {
        files['SKILL.md'] = f.readAsBytesSync();
        source = p;
      } else {
        throw SkillError('路径不存在：$p');
      }
    } else if (markdown != null && markdown.trim().isNotEmpty) {
      files['SKILL.md'] = Uint8List.fromList(utf8.encode(markdown));
      source = 'paste';
    } else {
      throw SkillError('要么给路径，要么给 SKILL.md 内容');
    }

    // 包里常多套一层目录（foo/foo/SKILL.md）：找含 SKILL.md 的最浅路径当根
    final root = _findRoot(files.keys);
    if (root == null) throw SkillError('没找到 SKILL.md —— 技能包根目录必须有它');

    final mdPath = root.isEmpty ? 'SKILL.md' : '${root}SKILL.md';
    final mdBytes = files[mdPath];
    if (mdBytes == null) throw SkillError('找不到 SKILL.md');
    final mdText = textio.decodeBytes(mdBytes).text;
    final meta = _parseFrontmatter(mdText);
    final displayName =
        (meta['name'] ?? '').trim().isEmpty ? _baseName(root) : meta['name']!.trim();

    final existing = list(pid);
    // 中文名做 slug 会全被剥成 "skill"，两个不同技能就会互相覆盖 ——
    // 所以：同名视为重装（替换），不同名撞 slug 就往后顺延 -2/-3。
    var slug = slugifySkill(displayName);
    final sameName = existing
        .where((s) => s.slug == slug && s.name == displayName)
        .firstOrNull;
    if (sameName == null && existing.any((s) => s.slug == slug)) {
      var n = 2;
      while (existing.any((s) => s.slug == '$slug-$n')) {
        n++;
      }
      slug = '$slug-$n';
    }
    final old = existing.where((s) => s.slug == slug).firstOrNull;
    if (old == null && existing.length >= maxSkills) {
      throw SkillError('单个项目最多 $maxSkills 个技能包');
    }

    final target = Directory(dirOf(pid, slug));
    if (target.existsSync()) target.deleteSync(recursive: true);
    target.createSync(recursive: true);

    var count = 0;
    for (final e in files.entries) {
      if (!e.key.startsWith(root)) continue;
      final rel = e.key.substring(root.length);
      if (rel.isEmpty || rel.endsWith('/')) continue;
      final out = File('${target.path}/$rel')
        ..parent.createSync(recursive: true);
      out.writeAsBytesSync(e.value, flush: true);
      count++;
    }

    final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
    final next = SkillMeta(
      slug: slug,
      name: displayName,
      description: meta['description'] ?? '',
      whenToUse: meta['when_to_use'] ?? '',
      version: meta['version'] ?? '',
      license: meta['license'] ?? '',
      enabled: old?.enabled ?? true,
      autoLoad: old?.autoLoad ?? autoLoad,
      files: count,
      chars: mdText.length,
      installedAt: old?.installedAt ?? now,
      updatedAt: now,
      source: source,
      hash: _shortHash(mdText),
      builtin: builtin || (old?.builtin ?? false),
    );
    _save(pid, [...existing.where((s) => s.slug != slug), next]);
    return next;
  }

  List<String> filesOf(String pid, String slug) {
    final dir = Directory(dirOf(pid, slug));
    if (!dir.existsSync()) return const [];
    final base = dir.path.replaceAll('\\', '/');
    final out = [
      for (final e in dir.listSync(recursive: true))
        if (e is File) e.path.replaceAll('\\', '/').substring(base.length + 1)
    ]..sort();
    return out;
  }

  String readFile(String pid, String slug, String rel) {
    final clean = rel.replaceAll('\\', '/');
    if (clean.contains('..')) throw SkillError('非法路径');
    final f = File('${dirOf(pid, slug)}/$clean');
    if (!f.existsSync()) throw SkillError('文件不存在：$clean');
    return textio.readText(f);
  }

  SkillMeta setFlags(String pid, String slug, {bool? enabled, bool? autoLoad}) {
    final all = list(pid);
    final hit = all.where((s) => s.slug == slug).firstOrNull;
    if (hit == null) throw SkillError('技能包不存在：$slug');
    if (enabled != null) hit.enabled = enabled;
    if (autoLoad != null) hit.autoLoad = autoLoad;
    hit.updatedAt = DateTime.now().millisecondsSinceEpoch / 1000.0;
    _save(pid, all);
    return hit;
  }

  bool remove(String pid, String slug) {
    final all = list(pid);
    final before = all.length;
    all.removeWhere((s) => s.slug == slug);
    if (all.length == before) return false;
    final dir = Directory(dirOf(pid, slug));
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    _save(pid, all);
    return true;
  }

  /// 写正文时要注入的技能：`auto_load` 且启用的。
  List<SkillMeta> autoLoaded(String pid) =>
      [for (final s in list(pid)) if (s.enabled && s.autoLoad) s];

  // ---------------------------------------------------------------- 内部

  static String? _findRoot(Iterable<String> paths) {
    final candidates = <String>[];
    for (final p in paths) {
      if (p == 'SKILL.md') candidates.add('');
      // 只剥掉 'SKILL.md'（8 个字符），保留前面的目录分隔符：
      // 剥 9 个会把 'novel/SKILL.md' 变成 'novel'，拼出来就是 'novelSKILL.md'。
      if (p.endsWith('/SKILL.md')) candidates.add(p.substring(0, p.length - 8));
    }
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => a.length.compareTo(b.length));   // 最浅的优先
    return candidates.first;
  }

  static String _baseName(String root) {
    final r = root.endsWith('/') ? root.substring(0, root.length - 1) : root;
    if (r.isEmpty) return 'skill';
    return r.split('/').last;
  }

  /// 只解析 frontmatter 里我们关心的几个键（不引 YAML 解析器）。
  static Map<String, String> _parseFrontmatter(String md) {
    final out = <String, String>{};
    if (!md.startsWith('---')) {
      final h1 = RegExp(r'^#\s+(.+)$', multiLine: true).firstMatch(md);
      if (h1 != null) out['name'] = h1.group(1)!.trim();
      return out;
    }
    final end = md.indexOf('\n---', 3);
    if (end < 0) return out;
    for (final line in md.substring(3, end).split('\n')) {
      final i = line.indexOf(':');
      if (i <= 0) continue;
      final key = line.substring(0, i).trim();
      var value = line.substring(i + 1).trim();
      if (value.startsWith('"') && value.endsWith('"') && value.length >= 2) {
        value = value.substring(1, value.length - 1);
      }
      if (value.startsWith('|') || value.startsWith('>')) continue;
      if (const {'name', 'description', 'when_to_use', 'version', 'license'}
          .contains(key)) {
        out[key] = value;
      }
    }
    if ((out['name'] ?? '').isEmpty) {
      final h1 = RegExp(r'^#\s+(.+)$', multiLine: true).firstMatch(md);
      if (h1 != null) out['name'] = h1.group(1)!.trim();
    }
    return out;
  }

  static String _shortHash(String text) {
    var h = 0;
    for (final c in text.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }
}

/// 技能名 → 目录名。只留小写字母数字与 `._-`，与 Python 的 slug 规则一致。
String slugifySkill(String raw) {
  final lower = raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9._-]+'), '-');
  final trimmed = lower.replaceAll(RegExp(r'^[-.]+|[-.]+$'), '');
  final s = trimmed.isEmpty ? 'skill' : trimmed;
  return s.length > 64 ? s.substring(0, 64) : s;
}
