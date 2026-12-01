/// 固有知识库：每本书从出生就带着的那一组东西。
///
/// 三件事，一个入口（与 Python 版 `engine/snevol/project/builtin.py` 同一套判据）：
/// 1. 保留分组「固有知识库」——建项目时先建它，于是它永远排在分组列表第一位。
/// 2. 两篇常驻文档：
///    - `必须记忆`（always=true）：每章写作都进上下文，只有 250 字左右 ——
///      超了会被 inject 的常驻预算切掉，写长了等于没写。
///    - `任务日志`（always=false）：每次任务结束**自动追加一行**，不注入、不检索。
/// 3. 十套题材规范预装，全部 `enabled=false`：每套正文 5.5k-8.6k 字，两套同时
///    自动加载就吃满正文预算，模型会读到一半规范就开始写。只在明确题材时开一套。
///
/// 幂等：重复调用只补缺失的部分，不覆盖用户改过的记忆、不改已有技能的开关。
library;

import 'dart:convert';
import 'dart:io';

import 'knowledge.dart';
import 'paths.dart';
import 'skills.dart';
import 'store_api.dart';

/// 保留分组名。界面按第一个分组渲染，故建项目时先建它。
const String builtinGroup = '固有知识库';
const String builtinMemoryTitle = '必须记忆';
const String builtinLogTitle = '任务日志';

/// 任务日志上限：超出后从最旧的行开始删。
const int builtinLogMaxRows = 400;
const int builtinLogMaxChars = 40000;

/// 与 Python 版逐字一致。engine/prompts/builtin/ 下有同名文件时以文件为准 ——
/// 两套引擎读同一份文本，才不会出现「一边改了另一边没改」。
const String _memoryFallback = '''# 必须记忆

## 本书铁律（改这里，别改引擎）

- 主角底线：
- 全书不许出现：
- 称呼与视角：
- 时间线基准：

## 写法纪律

1. 写正文前先判题材，只在「固有知识库」里挑 **一套** 题材规范，用 load_skill 读它的
   「四、结构节奏」与「三、开局工程」；同时开两套等于没有规范。
2. 排剧情 / 写大纲时用规范里的 `assets/卷纲模板.md` 与 `references/02_结构节奏.md`，
   不要凭印象排章节。
3. 每章必须有一次**可数的**兑付（名次、位分、资源、关系状态、真相条数）——
   说不出来这一章兑付了什么，就是没兑付。
4. 任务结束后在「任务日志」补一句自己的判断（引擎已自动记一行事实）。

## 预算说明

本文件超过 400 字后，超出的部分不会进上下文；长设定请另建资料，别往这里堆。
''';

const String _logSeedFallback = '''# 任务日志

引擎在每次任务结束时自动追加一行：时间 · 任务 · 对象 · 结果 · 模型 · 消耗 · 总结。
**只追加，不改写**；要补背景就在下面写「备注：…」。

| 时间 | 任务 | 对象 | 结果 | 总结 |
|---|---|---|---|---|
''';

class BuiltinKit {
  BuiltinKit(this.store)
      : kb = KnowledgeBase(store),
        skills = SkillStore(store);

  final StoreApi store;
  final KnowledgeBase kb;
  final SkillStore skills;

  /// 十套题材规范的位置：环境变量 > 仓库根（engineRoot 的上一级）> 可执行目录。
  static String? modsRoot() {
    final env = Platform.environment['SNEVOL_MODS_DIR'];
    if (env != null && env.trim().isNotEmpty) {
      final d = Directory(env.trim());
      if (d.existsSync()) return d.path;
    }
    final repo = Directory('${Paths.engineRoot}/../mods');
    if (repo.existsSync()) return repo.path;
    final near = Directory('${File(Platform.resolvedExecutable).parent.path}/mods');
    if (near.existsSync()) return near.path;
    return null;
  }

  static String _seed(String name, String fallback) {
    try {
      final f = File('${Paths.engineRoot}/prompts/builtin/$name');
      if (!f.existsSync()) return fallback;
      return f.readAsStringSync();
    } catch (_) {
      return fallback;
    }
  }

  KDoc? _findDoc(String pid, String title) {
    final docs = kb.listDocs(pid);
    for (final d in docs) {
      if (d.group == builtinGroup && d.title == title) return d;
    }
    for (final d in docs) {
      if (d.title == title) return d;
    }
    return null;
  }

  KDoc? memoryDoc(String pid) => _findDoc(pid, builtinMemoryTitle);

  /// 老书补建：这个功能上线前建的书没有分组。第一次打开它的知识库时补一次，
  /// 之后每次只读一遍 index.json 就返回。
  ///
  /// 为什么放在「读知识库」时做，而不是启动时批量扫：建一本要拷 1MB 规范，
  /// 七本书就是七次；而用户一天可能只翻一本书。按需补，谁打开谁付这笔时间。
  bool ensureIfMissing(String pid) {
    if (kb.groupList(pid).contains(builtinGroup) && memoryDoc(pid) != null) {
      return false;
    }
    ensure(pid);
    return true;
  }

  /// 建组 + 补文档 + 预装规范。任何一步失败都不抛，返回做成了什么。
  Map<String, Object?> ensure(String pid,
      {bool installMods = true, bool force = false}) {
    final out = <String, Object?>{
      'group': builtinGroup,
      'docs': <String>[],
      'skills': 0,
      'created': <Map<String, String>>[],
      'errors': <String>[],
    };
    final created = out['created'] as List<Map<String, String>>;
    final errors = out['errors'] as List<String>;

    try {
      kb.createGroup(pid, builtinGroup);
      // 老书是后补的，createGroup 只会追加；挪到第一个，和新建书保持一致
      kb.promoteGroup(pid, builtinGroup);
    } catch (e) {
      errors.add('建组失败：$e');
    }

    for (final spec in [
      (builtinMemoryTitle, _seed('memory.md', _memoryFallback), true),
      (builtinLogTitle, _seed('log_seed.md', _logSeedFallback), false),
    ]) {
      try {
        if (_findDoc(pid, spec.$1) == null) {
          final id = kb.addDoc(
            pid,
            title: spec.$1,
            text: spec.$2,
            kind: 'note',
            scope: 'global',
            group: builtinGroup,
            always: spec.$3,
            source: 'builtin',
            note: spec.$3 ? '每章都会进上下文，只放硬设定' : '任务结束自动追加，不用检索',
          );
          created.add({'id': id, 'title': spec.$1});
        }
        (out['docs'] as List<String>).add(spec.$1);
      } catch (e) {
        errors.add('写《${spec.$1}》失败：$e');
      }
    }

    // 测试与压测用 SNEVOL_BUILTIN_MODS=0 关掉预装：拷 1MB 规范会拖慢建书。
    final skip = Platform.environment['SNEVOL_BUILTIN_MODS'] == '0';
    if (installMods && !skip) {
      try {
        out['skills'] = _installMods(pid, force: force);
      } catch (e) {
        errors.add('预装规范失败：$e');
      }
    }
    return out;
  }

  int _installMods(String pid, {bool force = false}) {
    final base = modsRoot();
    if (base == null) {
      // 静默返回 0 会让「装好了」和「一套没装」长得一模一样 —— 线上表现是
      // 模型完全不知道有规范可用，接口却报正常。宁可吵。
      throw StateError('找不到题材规范目录：设 SNEVOL_MODS_DIR，'
          '或把 mods/ 放到程序目录下（engineRoot=${Paths.engineRoot}）');
    }
    final existing = skills.list(pid);
    final have = {for (final s in existing) s.slug};
    // 修复模式只重装「不完整」的那些：全部重装要多写 1MB，没必要
    final broken = force ? _brokenPacks(pid, existing).toSet() : <String>{};
    var n = 0;
    final dirs = Directory(base)
        .listSync()
        .whereType<Directory>()
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final d in dirs) {
      if (!File('${d.path}/SKILL.md').existsSync()) continue;
      // 目录名 01_xuanhuan 只是排序用；真正的 slug 由 frontmatter 的
      // `name: xuanhuan 玄幻魔法` 决定。已经装过同名的不重复装。
      final expect = d.path.replaceAll('\\', '/').split('/').last.split('_').last;
      // 已装过就跳过 —— 除非是「修复」请求：/builtin 的 POST 语义是把缺的补齐，
      // 用户删掉某个包的 references 后，只读检查看不出来，跳过也修不回来。
      final installed = have.any((s) => s == expect || s.startsWith('$expect-'));
      final damaged = broken.any((b) => b == expect || b.startsWith('$expect-'));
      if (installed && !damaged) continue;
      try {
        final meta = skills.install(pid: pid, path: d.path, builtin: true);
        // **默认不启用**：只装文件，不占上下文。
        skills.setFlags(pid, meta.slug, enabled: false, autoLoad: false);
        have.add(meta.slug);
        n++;
      } catch (_) {
        // 单套坏掉不该拖垮建书
      }
    }
    return n;
  }

  /// 把一次任务的收尾追加进《任务日志》。**永不抛**。
  ///
  /// [summary] 用 agent 自己的收尾汇报（截 240 字），不额外调一次模型 ——
  /// 那等于每做一件事付一次总结费，而汇报本来就写在 final 里。
  bool logTask(
    String pid, {
    required String kind,
    String subject = '',
    bool ok = true,
    String summary = '',
    String model = '',
    int inTokens = 0,
    int outTokens = 0,
    int elapsedMs = 0,
    String chapter = '',
  }) {
    try {
      final doc = _findDoc(pid, builtinLogTitle);
      if (doc == null) return false;
      final f = File(kb.textFile(pid, doc.id));
      final body = f.existsSync() ? f.readAsStringSync() : _logSeedFallback;
      final next = _append(
        body,
        _row(
          kind: kind,
          subject: subject,
          ok: ok,
          summary: summary,
          model: model,
          inTokens: inTokens,
          outTokens: outTokens,
          elapsedMs: elapsedMs,
          chapter: chapter,
        ),
      );
      return kb.updateDoc(pid, doc.id, text: next);
    } catch (_) {
      return false; // 记账失败不能影响已经返回给用户的结果
    }
  }

  static String _row({
    required String kind,
    required String subject,
    required bool ok,
    required String summary,
    required String model,
    required int inTokens,
    required int outTokens,
    required int elapsedMs,
    required String chapter,
  }) {
    String cell(String s, int limit) {
      final one = s.replaceAll(RegExp(r'\s+'), ' ').replaceAll('|', '／');
      return one.length > limit ? '${one.substring(0, limit)}…' : one;
    }

    final cost = (inTokens > 0 || outTokens > 0)
        ? '${inTokens ~/ 1000}kin/${outTokens ~/ 1000}kout'
        : '';
    final obj = cell(chapter.isNotEmpty ? chapter : (subject.isNotEmpty ? subject : '-'), 28);
    final tail = [
      if (model.isNotEmpty) cell(model, 24),
      if (cost.isNotEmpty) cost,
      if (elapsedMs > 0) '${elapsedMs ~/ 1000}s',
    ].join(' · ');
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '| ${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)} '
        '| ${cell(kind, 10)} | $obj | ${ok ? '成功' : '失败'} | ${cell(summary, 140)}'
        '${tail.isEmpty ? '' : '（$tail）'} |\n';
  }

  /// 追加一行；超上限时从最旧的表格行开始删（标题与表头不动）。
  static String _append(String body, String row) {
    var text = '${body.trimRight()}\n$row';
    var lines = const LineSplitter().convert(text);

    bool isRow(String ln) =>
        ln.startsWith('| ') &&
        '|'.allMatches(ln).length >= 5 &&
        !ln.startsWith('| 时间 |') &&
        !RegExp(r'^\|[\s\-|]+\|$').hasMatch(ln);

    var rows = [
      for (var i = 0; i < lines.length; i++)
        if (isRow(lines[i])) i
    ];
    if (rows.length > builtinLogMaxRows) {
      final drop = rows.take(rows.length - builtinLogMaxRows).toSet();
      lines = [
        for (var i = 0; i < lines.length; i++)
          if (!drop.contains(i)) lines[i]
      ];
    }
    var out = lines.join('\n');
    while (out.length > builtinLogMaxChars) {
      final idx = [
        for (var i = 0; i < lines.length; i++)
          if (isRow(lines[i])) i
      ];
      if (idx.length <= 20) break;
      lines = [...lines]..removeAt(idx.first);
      out = lines.join('\n');
    }
    return out.endsWith('\n') ? out : '$out\n';
  }

  /// 返回「目录里文件数少于安装时记录」的包名。空列表=都完整。
  List<String> _brokenPacks(String pid, List<SkillMeta> all) {
    final bad = <String>[];
    for (final s in all) {
      if (!s.builtin) continue;
      final dir = Directory(skills.dirOf(pid, s.slug));
      if (!dir.existsSync() || !File('${dir.path}/SKILL.md').existsSync()) {
        bad.add(s.slug);
        continue;
      }
      final n = dir.listSync(recursive: true).whereType<File>().length;
      if (s.files > 0 && n < s.files) bad.add(s.slug);
    }
    return bad;
  }

  Map<String, Object?> stats(String pid) {
    final base = modsRoot();
    final all = skills.list(pid);
    return {
      'group': builtinGroup,
      'memory': memoryDoc(pid) != null,
      'log': _findDoc(pid, builtinLogTitle) != null,
      'mods_dir': base ?? '',
      'mods_available': base == null
          ? 0
          : Directory(base)
              .listSync()
              .whereType<Directory>()
              .where((d) => File('${d.path}/SKILL.md').existsSync())
              .length,
      'installed': all.where((s) => s.builtin).length,
      'enabled': all.where((s) => s.enabled).length,
      // 单套被删了几个分册时，只看元信息永远是 10/10 —— 这里按磁盘实际文件数核一遍，
      // 好让 /builtin 能报出「有包不完整」，而不是等人发现写出来不带规范。
      'broken': _brokenPacks(pid, all),
    };
  }
}
