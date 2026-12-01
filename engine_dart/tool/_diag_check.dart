// 临时校验：拿真实章节验 `tailClosed` 的判据，别让启发式误伤正常稿子。
//
// 跑法：dart run tool/_diag_check.dart "<章节目录>"
import 'dart:io';

import '../lib/src/stream_diag.dart';

void main(List<String> args) {
  final dir = args.isEmpty ? '../project' : args.first;
  final d = Directory(dir);
  if (!d.existsSync()) {
    stderr.writeln('目录不存在：$dir');
    exit(2);
  }
  var total = 0;
  var flagged = 0;
  final hits = <String>[];
  for (final f in d.listSync().whereType<File>()) {
    if (!f.path.endsWith('.md')) continue;
    total++;
    final text = f.readAsStringSync();
    if (tailClosed(text)) continue;
    flagged++;
    hits.add('${f.path.split(Platform.pathSeparator).last}  ${text.length} 字  '
        '尾=${tailOf(text, 28)}');
  }
  stdout.writeln('检查 $total 章，判为「未收尾」$flagged 章');
  for (final h in hits) {
    stdout.writeln('  $h');
  }
}
