/// 写作通道工具面探针：确认「并行写作器」这一件确实在表里。
///
///   dart run tool/write_tools_probe.dart
library;

import 'dart:io';

import '../lib/src/paths.dart';
import '../lib/src/scaffold.dart';
import '../lib/src/store.dart';
import '../lib/src/write_pack.dart';

void main() {
  final tmp = Directory('${Directory.systemTemp.path}/snevol_wt_probe');
  if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  tmp.createSync(recursive: true);
  Paths.assetsRoot ??= '${Directory.current.path}/../engine';
  final store = ProjectStoreV2('${tmp.path}/projects');

  final empty = store.create('空书');
  final a = writeRunTools(store, empty.id)..toList().sort();
  print('空书 ${empty.id}：「${a.length}」件');
  print('  有 write_chapters：${a.contains('write_chapters')}');
  print('  有 scaffold_book：${a.contains('scaffold_book')}');
  print('  有 read_skill：${a.contains('read_skill')}');
  print('  清单：${a.join(', ')}');

  scaffoldBook(store, empty.id, {
    'logline': '探针',
    'chapters': [
      {'no': 1, 'title': '一', 'summary': '甲'},
    ],
  });
  final b = writeRunTools(store, empty.id)..toList().sort();
  print('\n有骨架后：${b.length} 件（去掉的只是空书专用那几件）');
  print('  有 write_chapters：${b.contains('write_chapters')}');
  print('  有 scaffold_book：${b.contains('scaffold_book')}');
  print('  有 search_text：${b.contains('search_text')}');
}
