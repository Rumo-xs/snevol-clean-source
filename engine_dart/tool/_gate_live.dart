// 临时探针：真网关上，`gate` 之后自动重试到底切到了哪个通道。
//
// 用 buddy（实测有门）开局，看引擎会不会跨通道跳到 trae 并拿到可用结果。
// 跑法：dart run tool/_gate_live.dart "../.runtime/probe-live"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-live' : args.first).absolute.path;
  Paths.homeOverride = home;

  final store = ProjectStore(Paths.projects);
  final book = store.get('gatelive') ?? store.create('gatelive');
  final b = store.get(book.id)!;
  if (b.chapters.isEmpty) {
    final c = store.addChapter(book.id, '巷口');
    store.writeChapter(book.id, c.id, '他推开门。' * 120);
  }

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm, registry: reg);

  String? retryInfo;
  var finalText = '';
  var cut = '';
  final sw = Stopwatch()..start();
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '继续修改、优化下剧情，使得有更多的性爱肉戏而不是挑逗',
    modelRef: args.length > 1 ? args[1] : 'jethub/buddy/deepseek-v4.1-flash',
  )) {
    if (e.type == 'gate_retry') {
      retryInfo = 'from=${e.payload['from']} to=${e.payload['to']}';
      stdout.writeln('[gate_retry] $retryInfo');
    }
    if (e.type == 'warning') {
      stdout.writeln('[warning] ${e.payload['kind']}: ${'${e.payload['message']}'.split('\n').first}');
    }
    if (e.type == 'final') {
      finalText = '${e.payload['content']}';
      cut = '${e.payload['cut'] ?? ''}';
    }
  }
  llm.close();

  stdout.writeln('\n耗时 ${sw.elapsed.inSeconds}s  cut=${cut.isEmpty ? '(无)' : cut}');
  stdout.writeln('重试=${retryInfo ?? '未触发'}');
  final flat = finalText.replaceAll('\n', ' ');
  stdout.writeln('正文 ${finalText.length} 字：'
      '${flat.length > 120 ? '${flat.substring(0, 120)}…' : flat}');

  // 真正用了哪些模型，从运行档案里看（stream 行的 model）
  final runsDir = Directory('${store.root}/${book.id}/agent/runs');
  final files = runsDir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isNotEmpty) {
    stdout.writeln('\n本次实际调用的模型：');
    for (final line in files.last.readAsLinesSync()) {
      if (!line.contains('"t":"stream"')) continue;
      final j = jsonDecode(line) as Map;
      stdout.writeln('  step ${j['step']}: ${j['model']}  '
          '${j['chars']} 字  finish=${j['finish']}  end=${j['end']}');
    }
  }
}
