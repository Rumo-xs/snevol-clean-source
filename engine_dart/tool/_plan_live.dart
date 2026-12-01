// 临时探针：**真模型**会不会用 `update_plan`。
//
// 机制通了不等于模型会用 —— 这条只看一件事：一次多步指令里，
// 它有没有在动手前写下计划，并且计划之后有没有收住。
//
// 隔离运行态（`.runtime/probe-live`），需要先把 jethub 的声明与密钥复制进去：
//   mkdir -p .runtime/probe-live/providers .runtime/probe-live/data/config/key
//   cp .runtime/providers/jethub.json .runtime/probe-live/providers/
//   cp .runtime/data/config/key/JETHUB_API_KEY.json .runtime/probe-live/data/config/key/
//
// 跑法：dart run tool/_plan_live.dart "../.runtime/probe-live"
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

const String _ch1 = '苏屹把车停在巷口。雨还没停，路灯在湿地上摊成一团黄。'
    '他在驾驶座上坐了十分钟，才把伞拿起来。\n\n'
    '门开的时候，南依柠正背对着他在洗杯子。水声很大，她没回头。'
    '"回来了。"她说。\n\n'
    '他"嗯"了一声，把伞靠在墙角。伞尖滴下来的水在地砖上聚成一小片。';

const String _ch2 = '第二天早上，南依柠先醒。她侧躺着看了一会儿苏屹的侧脸，'
    '然后轻手轻脚地下床。\n\n'
    '厨房里锅盖碰到灶台，响了一声。她在原地站了两秒，'
    '确认卧室那边没有动静，才继续。\n\n'
    '煎蛋的时候她把火调得很小，蛋黄还是流心的那种。'
    '她自己爱吃全熟的，但她记得他不吃硬的。';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-live' : args.first).absolute.path;
  Paths.homeOverride = home;
  final modelRef = args.length > 1 ? args[1] : 'jethub/buddy/deepseek-v4.1-flash';

  final store = ProjectStore(Paths.projects);
  final book = store.get('planlive') ?? store.create('planlive');
  if (book.chapters.isEmpty) {
    final a = store.addChapter(book.id, '巷口');
    store.writeChapter(book.id, a.id, _ch1);
    final b = store.addChapter(book.id, '流心的蛋黄');
    store.writeChapter(book.id, b.id, _ch2);
  }
  stdout.writeln('[live] 书=${book.id} 章=${store.get(book.id)!.chapters.length}');

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final picks = reg.candidates(caps: const ['chat', 'tools']);
  stdout.writeln('[live] 候选 ${picks.length} 个，用 $modelRef');

  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm);

  final seen = <String>[];
  var planCalls = 0;
  String stop = '';
  final sw = Stopwatch()..start();
  await for (final e in agent.run(
    bookId: book.id,
    instruction: '把 ch001 和 ch002 各读一遍，然后告诉我这两章之间在情绪推进上有没有断层',
    modelRef: modelRef,
  )) {
    if (e.type == 'tool_call') {
      final n = '${e.payload['name']}';
      seen.add(n);
      if (n == 'update_plan') {
        planCalls++;
        stdout.writeln('[plan] ${e.payload['args']}');
      }
    }
    if (e.type == 'tool_result') {
      final pv = '${e.payload['preview']}';
      if (pv.contains('多步') || pv.contains('【计划')) {
        stdout.writeln('[nudge] ${pv.split('\n').first}');
      }
    }
    if (e.type == 'stopped') stop = '${e.payload['reason']}';
    if (e.type == 'error') stop = 'ERROR ${e.payload['message']}';
    if (e.type == 'final') {
      stdout.writeln('\n[final] ${'${e.payload['content']}'.substring(0, '${e.payload['content']}'.length.clamp(0, 200))}');
    }
  }
  llm.close();

  stdout.writeln('\n耗时 ${sw.elapsed.inSeconds}s，工具序列：');
  stdout.writeln('  ${seen.join(' → ')}');
  stdout.writeln('update_plan 调用 $planCalls 次${stop.isEmpty ? '' : '，停止原因：$stop'}');

  final runsDir = Directory('${store.root}/${book.id}/agent/runs');
  if (runsDir.existsSync()) {
    final files = runsDir.listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    if (files.isNotEmpty) {
      stdout.writeln('\n最终计划（落盘的 plan 行）：');
      for (final line in files.last.readAsLinesSync()) {
        if (line.contains('"t":"plan"')) {
          stdout.writeln('  ${line.length > 300 ? line.substring(0, 300) : line}');
        }
      }
    }
  }
}
