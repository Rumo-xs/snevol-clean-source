// 正文写作器探针：直接调 draftByBeats，测「首字延迟 / 总耗时 / 输出量」。
//
//   dart run bin/beat_probe.dart [model] [字数]
//
// 为什么要有它：界面上的「等待首字…」只能说明"慢"，分不清是
//   · 上游没返回（prefill / 思考 / 排队）
//   · 回来得太慢（生成长，token 多）
//   · 中间被卡住（流没转发出去）
// 这个脚本把三者拆开：首字时间 = 上游开始吐字的时间，
// 总耗时 − 首字 = 实际生成时间，输出字数 / 生成时间 = 有效速度。

import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

Future<void> main(List<String> argv) async {
  final tmp = Directory.systemTemp.createTempSync('snevol-beat-');
  Paths.homeOverride = tmp.path;
  final projects = Directory('${tmp.path}/projects')..createSync(recursive: true);

  final repoRoot = File(Platform.script.toFilePath()).parent.parent.parent.path;
  final realKeyDir = '$repoRoot/.runtime/data/config/key';
  final providerDirs = [
    '$repoRoot/engine/providers',
    '$repoRoot/.runtime/providers',
  ];

  final store = ProjectStoreV2(projects.path);
  final registry = Registry(
      dirs: providerDirs, keyDir: realKeyDir, env: Platform.environment)
    ..reload();
  final llm = LlmClient(
      registry: registry, usage: UsageLog('${tmp.path}/usage.jsonl'));

  final model = argv.isNotEmpty ? argv.first : 'opencode/grok-4.7';
  // 第三参数 = 思考强度挡位（low/medium/high），空 = 用厂商默认
  final effort = argv.length > 2 ? argv[2] : '';
  if (effort.isNotEmpty) llm.requestEffort = effort;
  final target = argv.length > 1 ? (int.tryParse(argv[1]) ?? 1200) : 1200;
  final book = store.create('探针', premise: '雨夜室内对峙');
  stdout.writeln('模型=$model  目标=$target 字  挡位=${effort.isEmpty ? "默认" : effort}');

  final beats = planBeats(target, seg: target);
  stdout.writeln('分段: ${beats.length} 段 × ${beats.first.target} 字');

  final sw = Stopwatch()..start();
  var firstAt = -1;
  final buf = StringBuffer();
  final notes = <String>[];

  final res = await draftByBeats(
    llm: llm,
    prompts: PromptStore.instance,
    modelRef: model,
    system: PromptStore.instance.get('sys.craft.draft'),
    beats: beats,
    chapter: 'ch001',
    goal: '',
    blocks: const {},
    instruction: '写一段室内对峙，对话占比高，景物具体',
    userBase: '',
    bookId: book.id,
    emit: (ev, data) {
      if (ev == 'sub_delta') {
        if (firstAt < 0) firstAt = sw.elapsedMilliseconds;
        buf.write('${data['content']}');
      } else if (ev == 'sub_note') {
        notes.add('${data['content']}');
      }
    },
  );

  final total = sw.elapsedMilliseconds;
  final out = buf.length;
  final gen = firstAt > 0 ? total - firstAt : 0;
  stdout.writeln('---');
  stdout.writeln('首字 ${firstAt < 0 ? '-' : '${firstAt}ms'}   '
      '总 ${total}ms  生成 ${gen}ms');
  stdout.writeln('输出 $out 字' +
      (gen > 0 ? '  有效速度 ${(out * 1000 / gen).toStringAsFixed(1)} 字/秒' : ''));
  try {
    final r = res.reply;
    if (r != null) {
      stdout.writeln('usage in=${r.usage.input} out=${r.usage.output} '
          'cached=${r.usage.cached} finish=${r.finish}');
    }
  } catch (e) {
    stdout.writeln('usage 读取失败: $e');
  }
  if (notes.isNotEmpty) {
    stdout.writeln('进度: ${notes.take(4).join(' | ')}');
  }
  stdout.writeln('首 60 字: ${buf.toString().replaceAll('\n', ' ').substring(0, out.clamp(0, 60))}');
}
