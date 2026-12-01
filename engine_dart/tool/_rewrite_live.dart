// 真机验收：agent 能否听懂「重新写1-5章 + 风格要求」并输出 rewrite 意图。
//
// 跑法：
//   SNEVOL_PROMPTS_DIR=<APP_ROOT>/engine_dart/prompts/zh \
//     dart run tool/_rewrite_live.dart
//
// 只跑意图层（一次极轻的模型调用，约 200 token），不写正文、不花钱写稿。
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/models.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/write_plan.dart';

Future<void> main() async {
  Paths.homeOverride = '<APP_ROOT>/.runtime';
  Paths.assetsRoot = '<APP_ROOT>/engine';

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(
    registry: reg,
    usage: UsageLog('${Paths.data}/usage.jsonl'),
  );

  const instruction = '语言风格得改，要平时，像网络爽文一样，不要太压抑，重新写1到五章，不要偷懒';
  final book = Project(id: 'probe', title: '探针', chapters: [
    for (var i = 1; i <= 5; i++) Chapter(id: 'ch00$i', title: '第$i章'),
  ]);

  final cases = <String, String>{
    '重写': instruction,
    '补写': '写1-5章正文，每章3000字',
  };

  for (final e in cases.entries) {
    final plan = await planWrite(
      llm: llm,
      book: book,
      instruction: e.value,
      chapterId: '',
      modelRef: 'jethub/buddy/deepseek-v4.1-flash',
    );
    final intent = plan.toIntent();
    print('--- ${e.key}');
    print('  action=${plan.action} mode=${plan.mode}');
    print('  chapters=${plan.chapterNumbers}');
    print('  goal=${plan.goal}');
    print('  intent.mode=${intent.mode} why=${intent.why}');
    final ok = e.key == '重写'
        ? plan.action == 'write_batch' && plan.mode == 'rewrite'
        : plan.action == 'write_batch' && plan.mode == 'fill';
    print('  ${ok ? '✓ 通过' : '✗ 未通过'}');
  }
  llm.close();
}
