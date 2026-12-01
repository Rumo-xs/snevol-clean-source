/// 实测 agent 的插图/文字工具：真建一本临时书、真写章节、真改正文。
/// 不起服务、不碰真实书库。
///
///   dart run bin/illustration_ops_check.dart
library;

import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart' show Project;

import '../lib/src/store.dart';
import '../lib/src/tools.dart';

void check(String name, bool ok, String got) {
  stdout.writeln('${ok ? "OK  " : "FAIL"} $name  $got');
  if (!ok) exitCode = 1;
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-illu-');
  final store = ProjectStoreV2(tmp.path);
  final tools = Tools(store);
  try {
    final book = store.create('插图工具测试');
    final pid = book.id;
    store.addChapter(pid, '第一章');
    store.writeChapter(pid, 'ch001', '风雪里的宫城。\n\n她没回头。');

    // 造一张 1x1 PNG 放进图片库，insert 才有东西可插
    final png = File('${tmp.path}/x.png');
    png.writeAsBytesSync(const [
      137, 80, 78, 71, 13, 10, 26, 10,
      0, 0, 0, 13, 73, 72, 68, 82,
      0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137,
      0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 248, 207, 192, 240, 31, 0, 5, 0, 4, 255, 255, 130, 137, 3, 1,
      0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
    ]);
    // 直接走 store 的图片库入口（与 BookAssets.addImage 同一份 index.json）
    final imgDir = Directory('${tmp.path}/$pid/images')..createSync(recursive: true);
    png.copySync('${imgDir.path}/img001.png');
    File('${imgDir.path}/index.json').writeAsStringSync('''{
      "images": [{"id":"img001","file":"img001.png","title":"测试图","tags":[],"created":0,"width":0,"height":0}]
    }''');

    Future<String> run(String tool, Map<String, Object?> args) =>
        tools.execute(pid, tool, args);

    final list0 = await run('illustration_ops', {'action': 'list', 'chapter_id': 'ch001'});
    check('空章 list', list0.contains('还没有插图'), list0);

    final ins = await run('illustration_ops', {
      'action': 'insert', 'chapter_id': 'ch001', 'image_id': 'img001',
      'title': '风雪', 'width': '80', 'align': 'right', 'anchor': '风雪里的宫城。',
    });
    check('insert 回执', ins.contains('80% right'), ins.replaceAll('\n', ' / '));
    final afterIns = store.readChapter(pid, 'ch001');
    check('标记落在 anchor 段后',
        afterIns.contains('![风雪|w=80|align=right](images/img001.png)'),
        afterIns.replaceAll('\n', ' / '));

    final list1 = await run('illustration_ops', {'action': 'list', 'chapter_id': 'ch001'});
    check('list 能数出 1 张', list1.contains('共 1 张'), list1.replaceAll('\n', ' / '));

    final lay = await run('illustration_ops', {
      'action': 'layout', 'chapter_id': 'ch001', 'index': '1',
      'width': '40', 'align': 'left',
    });
    check('layout 回执', lay.contains('40% left'), lay.replaceAll('\n', ' / '));
    check('layout 真改了正文',
        store.readChapter(pid, 'ch001').contains('w=40|align=left'),
        store.readChapter(pid, 'ch001').replaceAll('\n', ' / '));

    final stats = await run('text_ops', {'action': 'stats', 'chapter_id': 'ch001'});
    check('stats 有插图数', stats.contains('1 张插图'), stats);

    final ind = await run('text_ops', {'action': 'indent', 'chapter_id': 'ch001'});
    check('indent 回执', ind.contains('首行缩进'), ind);
    check('indent 不动图片行',
        !store.readChapter(pid, 'ch001').contains('　　!['), 'ok');

    final rm = await run('illustration_ops', {
      'action': 'remove', 'chapter_id': 'ch001', 'index': '1',
    });
    check('remove 回执', rm.contains('已移除'), rm);
    check('remove 清掉标记',
        !store.readChapter(pid, 'ch001').contains('!['), 'ok');
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  }
}
