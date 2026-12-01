// 真机验证审稿能力：同一模型、两段文本（一段故意 AI 腔、一段刻意克制），
// 看它能不能把分打对、能不能指到具体句子。
//
//   SNEVOL_HOME=... dart run tool/verify_review.dart [modelRef]
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

/// 故意堆满 AI 腔。
const _bad = '''
　　陈默站在老宅门前，心中不禁涌起一阵复杂的情绪。空气仿佛凝固了一般，他感到一种
说不清道不明的酸涩在胸腔里蔓延开来。他的眼中闪过一丝不易察觉的悲伤，嘴角勾起一抹
苦涩的弧度。时间仿佛静止了，周围的一切都变得模糊起来。他知道，自己终究还是要面对
这一切的。他忍不住伸出手，指尖触碰到冰冷的门板，一股寒意顺着手指蔓延至全身。
他的心中五味杂陈，仿佛有什么东西正在一点点碎裂。他不禁想起了七年前离开时的那个
傍晚，那时的一切似乎都还历历在目。他感到自己的呼吸变得急促，心跳也在加速。他知道，
有些东西终究是回不去了。雨还在下，仿佛在诉说着什么，又仿佛什么都没有说。他深吸
一口气，努力让自己平静下来。他告诉自己，无论如何，都要走下去，都要面对。他的
眼中再次闪过一丝坚定的光芒，仿佛下定了某种决心。
''';

/// 刻意写成短句 + 具体动作。
const _good = '''
　　雨水漫过脚踝。陈默把裤脚往上挽了两圈，水还是从鞋口灌进去。

　　七号黑着。九号有电视的光，笑声被雨切断。

　　台阶上坐着一个人。塑料凳，腿用砖垫着。她脚边搁着搪瓷杯，杯里的水满了，雨点
还在往里跳。

　　「周姨。」

　　她眼皮抬了一下，目光碰了碰他的脸，落到鞋上。

　　「回来了。」

　　「等很久了？」

　　「天黑就坐这。」

　　「杯子谁的。」

　　「我的。」

　　「我妈呢。」

　　「不在。」

　　「上哪了。」

　　「不知道。」

　　周姨摇头。手指搓着外套边，搓下一截白线，线漂走。

　　「就今天。」

　　「谁让你等。」

　　「没人。雨大。」

　　她不看他。
''';

Future<void> main(List<String> args) async {
  final model = args.isNotEmpty ? args[0] : 'jethub/buddy/deepseek-v4.1-flash';
  Paths.ensureDirs();
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(registry: reg);
  PromptStore.useDir('prompts/zh');
  final ps = PromptStore.instance;

  for (final entry in [('AI 腔样本', _bad), ('克制样本', _good)]) {
    stdout.writeln('\n${'=' * 60}\n【${entry.$1}】${entry.$2.trim().length} 字');
    final r = await reviewProse(
      llm: llm, prompts: ps, modelRef: model, text: entry.$2,
    );
    stdout.writeln('解析：score=${r.score} blocking=${r.blocking} acceptable=${r.acceptable}');
    stdout.writeln('--- 审稿单 ---');
    stdout.writeln(r.raw);
  }
}
