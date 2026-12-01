import 'dart:io';
import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  Paths.homeOverride = Directory('../.runtime/write-e2e').absolute.path;
  final pid = args.isEmpty ? '5' : args[0];
  final store = ProjectStoreV2(Paths.projects);
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));

  await for (final ev in Agent(store: store, llm: llm).run(
    bookId: pid,
    instruction: '这本书现在什么情况',
    modelRef: 'jethub/buddy/deepseek-v4.1-flash',
    toolNames: const {},   // 不给工具，只为看上下文
  )) {
    if (ev.type == 'context') {
      final parts = (ev.payload['parts'] as List?) ?? const [];
      for (final p in parts) {
        final m = p as Map;
        print('  ${m['name']}  ${m['chars']} 字');
      }
      print('总字符 ${ev.payload['chars']}');
    }
    if (ev.type == 'delta') break;   // 看到正文就停，不烧钱
  }
  llm.close();
}
