import 'dart:convert';
import 'dart:io';
import '../lib/src/models.dart';
import '../lib/src/write_router.dart';

void main() {
  final raw = File('<APP_ROOT>/project/6/book.json').readAsStringSync();
  final book = Project.fromJson((jsonDecode(raw) as Map).map((k, v) => MapEntry('$k', v)));
  final cases = [
    '参考赘婿的肉戏描写，重新来润色第二章',
    '润色第二章',
    '重新来润色第二章',
  ];
  for (final c in cases) {
    final it = classifyWrite(book: book, instruction: c, chapterId: 'ch002');
    print('${it.kind.padRight(5)} 章=${it.chapters} n=${it.chapterNumber} '
        'where=${it.where} | $c  ← ${it.why}');
  }
}
