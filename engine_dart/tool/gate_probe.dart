/// 门禁探针：空书不许写正文；建完骨架才放行。
///
///   dart run tool/gate_probe.dart
library;

import 'dart:io';

import '../lib/src/paths.dart';
import '../lib/src/scaffold.dart';
import '../lib/src/store.dart';
import '../lib/src/tools.dart';

Future<void> main() async {
  final tmp = Directory('${Directory.systemTemp.path}/snevol_gate_probe');
  if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  tmp.createSync(recursive: true);
  Paths.assetsRoot ??= '${Directory.current.path}/../engine';
  final store = ProjectStoreV2('${tmp.path}/projects');
  final tools = Tools(store);
  final p = store.create('门禁探针');

  var r = await tools.execute(p.id, 'write_chapter', {
    'chapter_id': 'ch001',
    'content': '她自己写的开头。',
  });
  print('空书写正文 → ${r.split('\n').first}');
  print('  含引导：${r.contains('scaffold_book')}');

  print('骨架：${hasSkeleton(store, p.id)}');
  scaffoldBook(store, p.id, {
    'logline': '一个厨子的翻身',
    'chapters': [
      {'no': 1, 'title': '一碗汤', 'summary': '被泼了一身'},
    ],
  });
  print('建完骨架：章节 ${store.get(p.id)!.chapters.length}，'
      'hasSkeleton=${hasSkeleton(store, p.id)}');

  r = await tools.execute(p.id, 'write_chapter', {
    'chapter_id': 'ch001',
    'content': '她端着汤走进正厅，袖口还沾着灶灰。',
  });
  print('有骨架后写正文 → ${r.split('\n').first}');
  print('正文：${store.readChapter(p.id, 'ch001')}');
}
