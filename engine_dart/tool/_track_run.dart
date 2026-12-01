// 临时探针：**逐步跟踪**一次真实的 agent 运行。
//
// 目的不是"跑通"，是看清每一步到底发生了什么：
// 上下文多大、调了谁、返回多少字、为什么最后没收住。
// 跑的是项目 3 的**副本**（`.runtime/probe-3`），不动用户的书。
//
// 跑法：
//   dart run tool/_track_run.dart "../.runtime/probe-3" "3" "继续修改、优化下剧情，使得有更多的性爱肉戏而不是挑逗"
import 'dart:convert';
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home = Directory(args.isEmpty ? '../.runtime/probe-3' : args[0]).absolute.path;
  Paths.homeOverride = home;
  final pid = args.length > 1 ? args[1] : '3';
  final ins = args.length > 2
      ? args[2]
      : '继续修改、优化下剧情，使得有更多的性爱肉戏而不是挑逗';
  final modelRef = args.length > 3 ? args[3] : 'jethub/buddy/deepseek-v4.1-flash';

  // v2（book.json）与 v1（project.json）两种落盘格式并存：跟 serve.dart 一样先探测。
  final v2 = File('${Paths.projects}/$pid/${ProjectStoreV2.bookFile}').existsSync();
  final store = v2 ? ProjectStoreV2(Paths.projects) : ProjectStore(Paths.projects);
  final book = store.get(pid);
  if (book == null) {
    stderr.writeln('找不到书 $pid');
    exit(2);
  }
  stdout.writeln('[track] 《${book.title}》 ${book.chapters.length} 章，模型 $modelRef');

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm =
      LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));
  final agent = Agent(store: store, llm: llm, registry: reg);

  final sw = Stopwatch()..start();
  var step = 0;
  var toolCalls = 0;
  var streamed = 0;
  var written = 0;
  var readChars = 0;
  var finalText = '';
  var cut = '';
  var stop = '';

  await for (final e in agent.run(
    bookId: book.id,
    instruction: ins,
    modelRef: modelRef,
  )) {
    switch (e.type) {
      case 'thinking':
        step = (e.payload['step'] as num?)?.toInt() ?? step + 1;
        stdout.writeln('\n── 第 $step 步  (${sw.elapsed.inSeconds}s)');
      case 'delta':
        streamed += '${e.payload['content']}'.length;
      case 'tool_call':
        toolCalls++;
        final a = '${e.payload['args']}';
        stdout.writeln('   ▸ ${e.payload['name']}  ${a.length > 110 ? '${a.substring(0, 110)}…' : a}');
      case 'tool_result':
        final n = (e.payload['chars'] as num?)?.toInt() ?? 0;
        final nm = '${e.payload['name']}';
        if (nm == 'read_chapter' || nm == 'read_chapters') readChars += n;
        if (nm == 'write_chapter') written++;
        stdout.writeln('     ← $nm  ${n}字');
      case 'plan':
        stdout.writeln('   [plan] ${e.payload}');
      case 'warning':
        stdout.writeln('   [!] ${e.payload['kind']}: ${'${e.payload['message']}'.split('\n').first}');
      case 'gate_retry':
        stdout.writeln('   [gate] ${e.payload['message']}');
      case 'error':
        stop = 'ERROR ${e.payload['message']}';
        stdout.writeln('   [error] ${e.payload['message']}');
      case 'stopped':
        stop = '${e.payload['reason']}';
        stdout.writeln('   [stopped] $stop');
      case 'final':
        finalText = '${e.payload['content']}';
        cut = '${e.payload['cut'] ?? ''}';
    }
  }
  llm.close();

  final flat = finalText.replaceAll('\n', ' ');
  stdout.writeln('\n════ 汇总 ════');
  stdout.writeln('步数 $step · 工具 $toolCalls 次（其中写正文 $written 次）· '
      '读到 $readChars 字 · 流式输出 $streamed 字');
  stdout.writeln('耗时 ${sw.elapsed.inSeconds}s · cut=${cut.isEmpty ? '(无)' : cut}'
      '${stop.isEmpty ? '' : ' · stop=$stop'}');
  stdout.writeln('最终正文 ${finalText.length} 字：'
      '${flat.length > 200 ? '${flat.substring(0, 200)}…' : flat}');

  // 从运行档案里读每一步的 token 账 —— 这是解释「为什么慢、为什么贵」的唯一硬数据
  final runsDir = Directory('${store.root}/${book.id}/agent/runs');
  final files = runsDir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isNotEmpty) {
    stdout.writeln('\n════ 每步 token（${files.last.uri.pathSegments.last}）════');
    var tin = 0, tout = 0;
    for (final line in files.last.readAsLinesSync()) {
      if (!line.contains('"t":"stream"')) continue;
      final j = jsonDecode(line) as Map;
      final u = (j['usage'] as Map?) ?? const {};
      final i = (u['in'] as num?)?.toInt() ?? 0;
      final o = (u['out'] as num?)?.toInt() ?? 0;
      tin += i;
      tout += o;
      stdout.writeln('  step ${j['step']}: in $i / out $o · ${j['ms']}ms · '
          '${j['chars']}字 · finish=${j['finish']}');
    }
    stdout.writeln('  合计 in $tin / out $tout');
  }
}
