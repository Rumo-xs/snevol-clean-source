/// 一次性回填：给书库里已有的书补上「固有知识库」（分组 + 两篇文档 + 十套规范）。
///
/// 正常路径不需要跑它 —— 引擎在打开知识库/技能页时会自动补（ensureIfMissing）。
/// 这个脚本用于批量预置，或排查「某本书为什么没有」。
///
/// 用法：
///   dart run tool/backfill_builtin.dart <书库根目录>
///   dart run tool/backfill_builtin.dart <APP_ROOT>/project
library;

import 'dart:io';

import '../lib/src/builtin.dart';
import '../lib/src/knowledge.dart';
import '../lib/src/paths.dart';
import '../lib/src/store.dart';

void main(List<String> argv) {
  final root = argv.isNotEmpty ? argv.first : Paths.projects;
  final dir = Directory(root);
  if (!dir.existsSync()) {
    stderr.writeln('书库不存在：$root');
    exit(2);
  }
  // 这个脚本从 tool/ 跑，AppPaths 猜不到 engine 在哪（它按 bin/ 推）。
  // 不显式指一下，modsRoot() 会落到空，十套规范一套都装不上，还只写进 errors。
  final pkgRoot = File(Platform.script.toFilePath()).parent.parent.path;
  Paths.assetsRoot ??= Directory('$pkgRoot/../engine').absolute.path;

  final store = ProjectStoreV2(dir.path);
  final kb = KnowledgeBase(store);
  final kit = BuiltinKit(store);
  final books = store.listProjects();
  stdout.writeln('书库：$root（${books.length} 本）');

  var added = 0;
  for (final b in books) {
    final had = kb.groupList(b.id).contains(builtinGroup);
    Map<String, Object?> r;
    try {
      r = kit.ensure(b.id);
    } catch (e) {
      stdout.writeln('  ✗ ${b.id}：$e');
      continue;
    }
    final errs = (r['errors'] as List?) ?? const [];
    if (errs.isNotEmpty) stdout.writeln('  ⚠ ${b.id}：${errs.join('；')}');
    final groups = kb.groupList(b.id);
    final builtin = kit.stats(b.id);
    if (!had) added++;
    stdout.writeln('  ${had ? '·' : '+'} ${b.title}｜分组=${groups.join(',')}'
        '｜规范=${builtin['installed']}/${builtin['mods_available']}'
        '｜坏包=${builtin['broken']}');
  }
  stdout.writeln('完成：新补 $added 本，共 ${books.length} 本。');
}
