import 'dart:convert';
import 'dart:io';
import '../lib/src/models.dart';
import '../lib/src/write_router.dart';

void main() {
  final raw = File('<APP_ROOT>/project/门后/book.json').readAsStringSync();
  final book = Project.fromJson((jsonDecode(raw) as Map).map((k, v) => MapEntry('$k', v)));
  print('书 ${book.title} 章数 ${book.chapters.length}');
  print('前3章 id: ${book.chapters.take(3).map((c) => c.id).toList()}');
  final cases = [
    '润色下第11章，保证剧情不变下使其描写更生动，减少ai感',
    '润色下第11章',
  ];
  for (final c in cases) {
    final it = classifyWrite(book: book, instruction: c, chapterId: '');
    print('${it.kind.padRight(6)} 章=${it.chapters} n=${it.chapterNumber} | $c ← ${it.why}');
  }
}
