// 临时校验：`/v1/projects/:pid/traces` 现在到底给前端什么。
//
// 只读真实 run 文件，不写任何东西。跑法：
//   dart run tool/_trace_check.dart "../project" "我曾经包养的校花，成了顶头上司_全本"
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

void main(List<String> args) {
  final root = args.isEmpty ? '../project' : args[0];
  final pid = args.length > 1 ? args[1] : '我曾经包养的校花，成了顶头上司_全本';
  final store = ProjectStore(root);
  final runs = AgentRuns(store, pid);
  final dir = Directory('${store.root}/$pid/agent/runs');
  if (!dir.existsSync()) {
    stderr.writeln('没有 runs 目录：${dir.path}');
    exit(2);
  }
  final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.jsonl')).toList()
    ..sort((a, b) => b.path.compareTo(a.path));
  final usage = UsageLog('../.runtime/data/usage.jsonl');
  final usageRows = usage.all(bookId: pid);
  stdout.writeln('== 列表（面板「运行轨迹」每一行）== 账本 ${usageRows.length} 条');
  for (final f in files) {
    final id = f.path.split(RegExp(r'[\\/]')).last.replaceAll('.jsonl', '');
    final s = runs.summarize(id, usageRows: usageRows);
    stdout.writeln('${s['run']}  ${s['steps']} 步  ${s['tool_calls']} 工具  '
        '${s['total_in']}↑${s['total_out']}↓  '
        '${((s['elapsed_ms'] as int) / 1000).toStringAsFixed(0)}s  '
        'done=${s['done']}  cuts=${s['cuts']}'
        '${'${s['stop']}'.isEmpty ? '' : '  stop=${s['stop']}'}'
        '${'${s['error']}'.isEmpty ? '' : '  error=${'${s['error']}'.substring(0, 20)}…'}');
  }

  stdout.writeln('\n== 最近一次的详情事件（只打类型与关键字段）==');
  final latest = files.first.path.split(RegExp(r'[\\/]')).last.replaceAll('.jsonl', '');
  final evs = runs.events(latest);
  for (final e in evs.take(6)) {
    final t = '${e['type']}';
    stdout.writeln(t == 'step'
        ? "  step#${e['seq']} ${e['role']} tools=${(e['tools'] as List).join('/')} "
            "in=${e['in']} out=${e['out']} ms=${e['ms']} "
            "resp=${'${e['response']}'.replaceAll('\n', ' ').length}字"
        : '  $t ${e.toString().substring(0, e.toString().length.clamp(0, 140))}');
  }
  stdout.writeln('  …共 ${evs.length} 条事件');
  final end = evs.last;
  stdout.writeln('  end: ${end}');

  stdout.writeln('\n== 带截断标记的那次（沙箱探针）==');
  final probe = ProjectStore('../.runtime/probe-agent/projects');
  final pDir = Directory('${probe.root}');
  if (pDir.existsSync()) {
    for (final e in pDir.listSync().whereType<Directory>()) {
      final pr = AgentRuns(probe, e.path.split(RegExp(r'[\\/]')).last);
      final rd = Directory('${e.path}/agent/runs');
      if (!rd.existsSync()) continue;
      for (final f in rd.listSync().whereType<File>()) {
        final id = f.path.split(RegExp(r'[\\/]')).last.replaceAll('.jsonl', '');
        final s = pr.summarize(id);
        if ((s['cuts'] as int) == 0) continue;
        stdout.writeln('${e.path.split(RegExp(r'[\\/]')).last}/$id  cuts=${s['cuts']} '
            'stop=${s['stop']}');
        for (final ev in pr.events(id)) {
          if ('${ev['type']}' == 'cut') stdout.writeln('  cut 事件: $ev');
        }
      }
    }
  }
}
