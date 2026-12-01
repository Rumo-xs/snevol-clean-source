// 看一本书的剧情程式体检单（只读，不花钱）。
// 跑法：dart run tool/_plot_show.dart ../.runtime/plot-probe/projects/probe-plot/plot/program.json
import 'dart:convert';
import 'dart:io';

import '../lib/src/plot_check.dart';
import '../lib/src/plot_model.dart';
import '../lib/src/textio.dart';

void main(List<String> args) {
  if (args.isEmpty) {
    print('用法：dart run tool/_plot_show.dart <program.json>');
    exit(2);
  }
  final raw = jsonDecode(readText(File(args.first)));
  if (raw is! Map) {
    print('不是 JSON 对象：${args.first}');
    exit(2);
  }
  final p = PlotProgram.fromJson(raw.map((k, v) => MapEntry('$k', v)));
  final rep = checkProgram(p);
  print('${p.digest}\n${rep.digest}');
  for (final i in rep.issues) {
    print('${i.blocking ? '✗' : '!'} ${i.code} ${i.where} — ${i.message}');
  }
  print('\n单元 type 序列：${p.units.map((u) => u.type).join(' → ')}');
  print('单元层级序列：${p.units.map((u) => u.rung).join(' → ')}');
  print('章 beat 数：${p.chapters.map((c) => '${c.n}:${c.beats.length}环${c.rings.length}').join(' ')}');
}
