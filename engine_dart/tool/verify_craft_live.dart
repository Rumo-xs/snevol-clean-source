// 真模型验证：跑一段真实正文 + 一次润色，看工艺层能不能出稿。
//
//   SNEVOL_HOME=/tmp/xxx dart run tool/verify_craft_live.dart [modelRef]
//
// 会真花钱，所以只写一段 1000 字。目的是回答一个问题：
// 「新 prompt 在真模型上能不能产出可直接用的正文」，假模型答不了这个。
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

Future<void> main(List<String> args) async {
  final model = args.isNotEmpty ? args[0] : 'opencode/grok-4.7';
  Paths.ensureDirs();
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();

  final cands = reg.candidates(modelRef: model);
  if (cands.isEmpty) {
    stderr.writeln('模型不可用：$model');
    stderr.writeln('已加载 provider：${reg.all.map((p) => p.id).join(",")}');
    exit(2);
  }
  stdout.writeln('模型 $model → ${cands.first.$1.id}/${cands.first.$2.id}');

  final llm = LlmClient(registry: reg);
  PromptStore.useDir('prompts/zh');
  final prompts = PromptStore.instance;
  final miss = prompts.missing();
  if (miss.isNotEmpty) {
    stderr.writeln('提示词缺失：${miss.join(",")}');
    exit(3);
  }

  final beats = planBeats(1000);
  stdout.writeln('段数 ${beats.length}，每段 ${beats.first.target} 字\n');

  final res = await draftByBeats(
    llm: llm,
    prompts: prompts,
    modelRef: model,
    system: prompts.get('sys.craft.draft'),
    beats: beats,
    chapter: '第一章 雨夜归人',
    goal: '陈默雨夜回到阔别七年的老宅，发现门口坐着等他的人不是母亲。',
    blocks: {
      'premise': '现代都市。陈默七年前离家，母亲独居在城南老巷。',
      'characters': '陈默（长子）：想要确认母亲是否还活着｜周姨（邻居）：话少，眼神躲',
      'facts': '母亲三年前已停缴水电',
      'debts': '那把没带走的旧钥匙（计划本章回收）',
    },
    instruction: '写得冷、克制，多用动作少用心理。对话要短。',
    prevText: '雨从傍晚下到现在，巷子里的水已经漫过脚踝。',
    emit: (e, d) {
      if (e == 'sub_note') stdout.writeln('[${d['content']}]');
    },
  );

  stdout.writeln('\n===== 初稿 ${res.text.length} 字 =====');
  stdout.writeln(res.text);

  stdout.writeln('\n===== 润色 =====');
  final p = await polish(
    llm: llm,
    prompts: prompts,
    modelRef: model,
    text: res.text,
  );
  if (p == null) {
    stdout.writeln('润色未采用（长度跑偏或空返回）');
  } else {
    stdout.writeln('${res.text.length} → ${p.length} 字');
    stdout.writeln(p);
  }
}
