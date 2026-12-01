/// 真实书库体检：把每章 `.md` 转成文档 XML，再投影回纯文本，
/// 校验**正文一个字都没丢**。
///
///   dart run bin/doc_xml_scan.dart [书库目录]
///
/// 只读，不写任何文件。换格式之前先跑这个 —— 990 章跑得过，
/// 才谈得上动编辑器内核。
library;

import 'dart:io';

import '../lib/src/doc_xml.dart';
import '../lib/src/textio.dart';

final RegExp _img = RegExp(r'!\[[^\]]*\]\([^)]+\)');

/// 原文归一：去掉会被转换吃掉的标记，再去掉所有空白。
String _normSource(String md) =>
    md.replaceAll(_img, '').replaceAll('**', '').replaceAll('*', '').replaceAll(RegExp(r'\s'), '');

/// 投影归一：去掉插图占位（`[插图：标题]` / `[插图]`），再去空白。
String _normPlain(String plain) => plain
    .replaceAll(RegExp(r'\[插图[^\]]*\]'), '')
    .replaceAll('*', '')
    .replaceAll(RegExp(r'\s'), '');

void main(List<String> argv) {
  final root = argv.isNotEmpty ? argv.first : 'project';
  final dir = Directory(root);
  if (!dir.existsSync()) {
    stderr.writeln('找不到目录：$root');
    exitCode = 2;
    return;
  }

  final files = dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.md') && f.path.contains('chapters'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  if (files.isEmpty) {
    stderr.writeln('$root 下没有 chapters/*.md');
    exitCode = 2;
    return;
  }

  var ok = 0;
  var bad = 0;
  var chars = 0;
  var images = 0;
  final fails = <String>[];

  for (final f in files) {
    final md = readText(f);
    if (md.trim().isEmpty) {
      ok++;
      continue;
    }
    final xml = mdToXml(md);
    final plain = xmlToPlain(xml);
    images += _img.allMatches(md).length;
    final a = _normSource(md);
    final b = _normPlain(plain);
    chars += a.length;
    if (a == b) {
      ok++;
    } else {
      bad++;
      if (fails.length < 6) {
        // 找出第一个差异位置，便于定位
        var i = 0;
        while (i < a.length && i < b.length && a[i] == b[i]) {
          i++;
        }
        final at = i;
        String around(String s) =>
            s.substring((at - 10).clamp(0, s.length), (at + 20).clamp(0, s.length));
        fails.add('${f.path}\n    源: ${around(a)}\n    投影: ${around(b)}');
      }
    }
  }

  stdout.writeln('章节文件：${files.length}');
  stdout.writeln('正文字符：$chars（去标记去空白）');
  stdout.writeln('插图标记：$images');
  stdout.writeln('无损：$ok  有差异：$bad');
  for (final s in fails) {
    stdout.writeln('! $s');
  }
  if (bad > 0) exitCode = 1;
}
