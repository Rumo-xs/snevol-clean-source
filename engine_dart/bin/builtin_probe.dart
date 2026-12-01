/// 固有知识库探针：建一本书，看分组/两篇文档/十套规范是否到位，再记一条任务日志。
///
/// 用法（隔离运行态，不碰真实小说库）：
///   dart run bin/builtin_probe.dart
library;

import 'dart:io';

import '../lib/src/builtin.dart';
import '../lib/src/knowledge.dart';
import '../lib/src/skills.dart';
import '../lib/src/store.dart';

void main() {
  final root = Directory('${Directory.systemTemp.path}/snevol_builtin_probe')
    ..createSync(recursive: true);
  // 每次跑干净一点：只删自己建的那个临时目录
  final store = ProjectStore('${root.path}/projects');
  final p = store.create('固有库探针');
  final kb = KnowledgeBase(store);
  final sk = SkillStore(store);

  stdout.writeln('pid: ${p.id}');
  stdout.writeln('groups: ${kb.groupList(p.id)}');
  stdout.writeln('docs: ${[
    for (final d in kb.listDocs(p.id))
      '${d.id}/${d.title}/always=${d.always}/group=${d.group}/${d.chars}字'
  ]}');
  final all = sk.list(p.id);
  stdout.writeln('skills: ${all.length} 套，启用 ${all.where((s) => s.enabled).length} 套');
  stdout.writeln('slugs: ${[for (final s in all) '${s.slug}(builtin=${s.builtin})']}');
  stdout.writeln('--- systemAddon 摘要 ---');
  final addon = sk.systemAddon(p.id);
  stdout.writeln(addon.split('\n').take(6).join('\n'));
  stdout.writeln('…共 ${addon.length} 字');

  BuiltinKit(store).logTask(p.id,
      kind: '改章节',
      subject: '把第 3 章改成第一人称',
      ok: true,
      summary: '改完 3 章共 5200 字，保留了原有对话节奏。',
      model: 'ds-v4.1',
      inTokens: 12345,
      outTokens: 3210,
      elapsedMs: 88000,
      chapter: 'ch003');

  final log = (BuiltinKit(store).stats(p.id));
  stdout.writeln('stats: $log');
  final doc = kb.listDocs(p.id).firstWhere((d) => d.title == builtinLogTitle);
  stdout.writeln('--- 任务日志 ---');
  stdout.writeln(File(kb.textFile(p.id, doc.id)).readAsStringSync());
}
