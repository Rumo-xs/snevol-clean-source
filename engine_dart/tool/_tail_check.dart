import 'dart:io';
import '../lib/src/stream_diag.dart';
void main() {
  const cases = {
    '<answer>\n正文写完了。\n</answer>\n\n<artifacts>\nch002\n</artifacts>': true,
    '他推开门，雨落在肩上。': true,
    '他推开门，话说到一半': false,
    '<answer>只有一句</answer>': true,
  };
  var ok = 0;
  cases.forEach((s, want) {
    final got = tailClosed(s);
    stdout.writeln('${got == want ? '✓' : '✗'} tailClosed=${got} 期望 $want  ${s.replaceAll('\n', '⏎').substring(0, s.length.clamp(0, 46))}');
    if (got == want) ok++;
  });
  stdout.writeln('\n$ok/${cases.length} 通过');
  if (ok != cases.length) exit(1);
}
