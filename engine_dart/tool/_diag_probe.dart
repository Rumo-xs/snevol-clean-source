// 临时探针：验证「流诊断」在真实网关上能不能抓到两种「短」。
//
// 隔离运行态（SNEVOL_HOME 指向 .runtime/probe-diag），绝不碰真实账本。
// 跑法见文档 RUNTIME_DIAG.md。
import 'dart:convert';
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';

Future<void> main(List<String> args) async {
  final home = args.isEmpty ? '../.runtime/probe-diag' : args.first;
  Paths.homeOverride = Directory(home).absolute.path;
  final usage = UsageLog('${Paths.data}/usage.jsonl');
  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final withKey = [
    for (final p in reg.all)
      if (reg.keyFor(p.id) != null) p.id
  ];
  stdout.writeln('[probe] home=${Paths.home}');
  stdout.writeln('[probe] providerDirs=${Paths.userProviderDirs}');
  stdout.writeln('[probe] 有密钥=${withKey.isEmpty ? '(无)' : withKey.join('/')}');
  final pick = reg.candidates(caps: const ['chat']);
  if (pick.isEmpty) {
    stderr.writeln('[probe] 没有可用模型');
    exit(2);
  }
  final ref = '${pick.first.$1.id}/${pick.first.$2.id}';
  final llm = LlmClient(registry: reg, usage: usage);

  Future<void> once(String label, {int? maxTokens, required String prompt}) async {
    stdout.writeln('\n--- $label (maxTokens=${maxTokens ?? '默认'}) ---');
    final buf = StringBuffer();
    LlmReply? reply;
    await for (final d in llm.stream(
      modelRef: ref,
      messages: [
        {'role': 'user', 'content': prompt}
      ],
      maxTokens: maxTokens,
      purpose: 'probe.diag',
      bookId: '',
    )) {
      if (d.text.isNotEmpty) buf.write(d.text);
      if (d.reply != null) reply = d.reply;
      if (d.error != null) stdout.writeln('  error: ${d.error!.message}');
    }
    final r = reply;
    if (r == null) {
      stdout.writeln('  没有收尾帧');
      return;
    }
    stdout.writeln('  正文 ${r.content.length} 字，finish=${r.finish}');
    stdout.writeln('  diag: ${r.diag?.brief}');
    stdout.writeln('  cutReason: ${r.diag?.cutReason(r.content) ?? '(完整)'}');
  }

  await once('正常短回答', prompt: '只回两个字：收到');
  await once('强制撞上限', maxTokens: 12, prompt: '用中文写一段 300 字的景物描写');
  llm.close();

  stdout.writeln('\n--- usage.jsonl 末尾 ---');
  final lines = File('${Paths.data}/usage.jsonl').readAsLinesSync();
  for (final l in lines.reversed.take(2).toList().reversed) {
    final j = jsonDecode(l);
    stdout.writeln(jsonEncode(j));
  }
}
