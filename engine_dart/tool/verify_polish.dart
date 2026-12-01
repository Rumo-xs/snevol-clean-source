// 只验润色：输入一段**故意堆满 AI 腔**的文字，看它改完还剩多少、
// 以及有没有偷偷加内容。用法：
//
//   SNEVOL_HOME=... dart run tool/verify_polish.dart [modelRef]
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

/// AI 味指纹词：润色后应当显著减少。
const _fingerprints = [
  '仿佛', '似乎', '好像', '一丝', '一抹', '一缕', '不禁', '不由得',
  '忍不住', '空气仿佛凝固', '五味杂陈', '闪过一丝', '勾起一抹',
];

const _src = '''
　　陈默把裤脚挽到小腿，水还是从鞋口灌进去。他扶着门框走，红漆起泡，指甲一刮就掉。
七号黑着。九号有电视的光，笑声被雨切断。十一号台阶高出水面两级。

台阶上坐着人。塑料凳，腿用砖垫着。她脚边一只搪瓷杯，杯里的水满了，雨点还在往里跳。

「周姨。」

她眼皮抬了一下，目光碰了碰他的脸，落到鞋上。

「回来了。」

「等很久了？」

「天黑就坐这。」

陈默心里不禁涌起一阵酸涩，仿佛有什么东西在胸腔里慢慢裂开。他感到自己的呼吸变得
沉重起来，那些年的往事似乎一下子全都回来了。他的眼中闪过一丝不易察觉的悲伤。

「我妈呢。」

「不在。」

「上哪了。」

「不知道。」

周姨摇头。手指搓着外套边，搓下一截白线，线漂走。

「就今天。」

「谁让你等。」

「没人。雨大。」
''';

int countFingerprints(String t) {
  var n = 0;
  for (final w in _fingerprints) {
    n += w.allMatches(t).length;
  }
  return n;
}

Future<void> main(List<String> args) async {
  final model = args.isNotEmpty ? args[0] : 'opencode/grok-4.7';
  Paths.ensureDirs();
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg);
  PromptStore.useDir('prompts/zh');

  if (Platform.environment['RAW'] == '1') { await rawProbe(model); return; }
  final before = countFingerprints(_src);
  stdout.writeln('原文 ${_src.trim().length} 字，AI 指纹 $before 处\n');

  final out = await polish(
    llm: llm,
    prompts: PromptStore.instance,
    modelRef: model,
    text: _src.trim(),
  );

  if (out == null) {
    stdout.writeln('润色未采用（长度跑偏或空返回）');
    exit(1);
  }
  final after = countFingerprints(out);
  stdout.writeln('润色后 ${out.length} 字，AI 指纹 $after 处');
  stdout.writeln('长度比 ${(out.length / _src.trim().length * 100).toStringAsFixed(1)}%');
  stdout.writeln('\n===== 润色结果 =====\n$out');
  stdout.writeln('\n===== 判定 =====');
  stdout.writeln('指纹 ${before} → $after ${after < before ? '（下降）' : '（没降，需检查提示词）'}');
}

/// 直接拿原始返回，不经护栏 —— 只为诊断「为什么被挡」。
Future<void> rawProbe(String model) async {
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg);
  PromptStore.useDir('prompts/zh');
  final ps = PromptStore.instance;
  final buf = StringBuffer();
  await for (final d in llm.stream(
    modelRef: model,
    messages: [
      {'role': 'system', 'content': ps.get('sys.craft.polish')},
      {'role': 'user', 'content': ps.fill('usr.craft.polish', {'text': _src.trim()})},
    ],
    maxTokens: (_src.length * 1.4).round() + 2000,
    temperature: 0.55,
    purpose: 'craft.polish',
  )) {
    if (d.text.isNotEmpty) buf.write(d.text);
    if (d.error != null) {
      stdout.writeln('ERR ${d.error!.message}');
    }
  }
  final out = buf.toString().trim();
  stdout.writeln('RAW ${out.length} 字（原文 ${_src.trim().length}，比 ${(out.length / _src.trim().length * 100).toStringAsFixed(1)}%）');
  stdout.writeln(out);
}
