// 理解层实测：把用户那句话翻成 action，看对不对。
//
// 关键是**错别字和模糊表述**——正则判死的地方，模型应该能懂。
//
// 跑法：dart run tool/_plan_write.dart "../.runtime" 门后
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';
import '../lib/src/write_plan.dart';

Future<void> main(List<String> args) async {
  final home = Directory(args.isEmpty ? '../.runtime' : args[0]).absolute.path;
  Paths.homeOverride = home;
  Paths.projectsOverride = Directory('../project').absolute.path;
  final pid = args.length > 1 ? args[1] : '门后';

  final store = ProjectStoreV2(Paths.projects);
  final book = store.get(pid);
  if (book == null) {
    stderr.writeln('书 $pid 不存在');
    exit(2);
  }
  stdout.writeln('[plan] 书=${book.title} 章=${book.chapters.length}');

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg, usage: UsageLog('${Paths.data}/usage.jsonl'));

  final cases = <(String, String)>[
    // 指令, 期望 action
    ('损色下第11章，保证剧情不变下使其描写更生动，减少ai感', 'rewrite_chapter'),
    ('润色下第11章', 'rewrite_chapter'),
    ('第11章开头太干了，改一下，让它更有画面感', 'rewrite_section'),
    ('接着写第12章，写三千字', 'new_chapter'),
    ('第11章写得不错', 'chat'),
    ('第三章那个配角叫什么名字', 'chat'),
    ('把第11章的结尾重写，停在她开门那一刻', 'rewrite_section'),
    ('继续往下写', 'continue_chapter'),
    ('错了，我让你润色是修改第11章，不是让你在11章后面追加的，重新润色，控制11章字数在3000左右', 'rewrite_chapter'),
  ];

  var ok = 0;
  for (final (text, want) in cases) {
    final sw = Stopwatch()..start();
    final plan = await planWrite(
      llm: llm,
      book: book,
      instruction: text,
      chapterId: 'ch011',
      modelRef: 'jethub/buddy/deepseek-v4.1-flash',
    );
    final hit = plan.action == want;
    if (hit) ok++;
    stdout.writeln('${hit ? "✓" : "✗"} ${plan.action.padRight(17)}'
        '${hit ? "" : "（期望 $want）"} ${sw.elapsedMilliseconds}ms');
    stdout.writeln('    $text');
    stdout.writeln('    → ${plan.summary}');
    stdout.writeln('    字数=${plan.targetChars} scope=${plan.scope} keep=${plan.keep}');
  }
  llm.close();
  stdout.writeln('\n$ok/${cases.length} 条理解正确');
}
