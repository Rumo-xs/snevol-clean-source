// 探针：**一次调用能不能写满 8000 字**。
//
// 决定架构的那一个问题。「一次写整章」若做不到 7000 字以上，
// 就得退回分段；做得到，就不要分段，省掉接缝。
//
// 只看四件事：实际字数 / finish_reason / 耗时 / 每百字秒。
//
// 跑法：dart run tool/_longform_live.dart "../.runtime/probe-live" 8000
import 'dart:convert';
import 'dart:io';

import '../lib/src/llm.dart';
import '../lib/src/paths.dart';
import '../lib/src/runtime.dart';
import '../lib/src/stream_diag.dart';

const String _system = '''
你是中文长篇小说的执笔者。只输出正文，不要标题、不要任何说明、不要分节标题。

【硬要求】
1. 这一章不少于 {{min}} 字。写到 {{min}} 字之前不要收尾，不要总结，不要"未完待续"。
2. 开头紧接上一章结尾，不重新交代场景。
3. 对话要占三成以上，人物说话各有各的口癖，不许所有角色一个腔调。
4. 每个段落推进一件事：动作、信息、关系变化，任选其一。不要写"她感到"这类概述。
5. 不用四字成语堆砌，不用排比句收尾。
''';

const String _brief = '''
【全书前提】
周砚三十五岁，做建材生意，妻子陆春媛在区教育局。两人结婚九年，没有孩子。
他早就知道她有事，只是一直没去证实——证实了就得处理，他还没想好怎么处理。

【人物】
周砚：话少，习惯先看再动。生气时不提高音量，只把话说得更短。
陆春媛：体面，怕丢脸胜过怕失去。撒谎时会主动补充细节。

【上一章结尾】
他把车停在楼下，没有熄火。仪表盘的光落在手上，他看了很久，
才伸手把钥匙拧到底。发动机停的那一下，整栋楼都安静了。

【这一章要写的事】
周砚上楼，门没锁。客厅里有别人留下的痕迹，他一件件看过去，
没有发作。陆春媛回来时，他正坐在沙发上等她。两人吃饭，
谁也没提。这一章结束在他把碗放进水池、她终于开口的那一刻。

【目标】8000 字。
''';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/probe-live' : args.first).absolute.path;
  Paths.homeOverride = home;
  final target = args.length > 1 ? int.tryParse(args[1]) ?? 8000 : 8000;
  final modelRef =
      args.length > 2 ? args[2] : 'jethub/buddy/deepseek-v4.1-flash';
  // 第 4 个参数：把一段真实前情塞进上下文，测「上下文变长后出字速度掉多少」。
  // 这条决定 pack 能不能带上全章原文 —— 直接关系到 75 秒守不守得住。
  final padPath = args.length > 3 ? args[3] : '';
  final padChars = args.length > 4 ? int.tryParse(args[4]) ?? 4000 : 4000;
  var pad = '';
  if (padPath.isNotEmpty) {
    final f = File(padPath);
    if (f.existsSync()) {
      var t = f.readAsStringSync();
      if (t.length > padChars) t = t.substring(0, padChars);
      pad = '\n\n【前情】\n$t';
    }
  }

  final reg = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final llm = LlmClient(
    registry: reg,
    usage: UsageLog('${Paths.data}/usage.jsonl'),
  );

  final sys = _system.replaceAll('{{min}}', '$target');
  final sw = Stopwatch()..start();
  final buf = StringBuffer();
  LlmReply? reply;
  var ttfb = -1;
  var frames = 0;

  try {
    await for (final d in llm.stream(
      modelRef: modelRef,
      messages: [
        {'role': 'system', 'content': sys},
        {'role': 'user', 'content': '$_brief$pad'},
      ],
      caps: const ['chat', 'long_form'],
      purpose: 'probe.longform',
      temperature: 0.85,
    )) {
      if (d.text.isNotEmpty) {
        if (ttfb < 0) ttfb = sw.elapsedMilliseconds;
        frames++;
        buf.write(d.text);
      }
      if (d.reply != null) reply = d.reply;
      if (d.error != null) {
        stderr.writeln('ERROR ${d.error!.message}');
        break;
      }
    }
  } finally {
    llm.close();
  }

  final text = buf.toString().trim();
  final reasoning = reply?.reasoning ?? '';
  final u = reply?.usage;
  final fin = reply?.finish ?? '';
  final diag = reply?.diag;
  final cut = diag?.cutReason(text) ?? '';

  stdout.writeln('=== 一次调用长文实测 ===');
  stdout.writeln('模型        $modelRef');
  stdout.writeln('目标字数    $target');
  stdout.writeln('前情填充    ${pad.length} 字');
  stdout.writeln('实际字数    ${text.length}（${(text.length / target * 100).toStringAsFixed(0)}%）');
  stdout.writeln('finish      ${fin.isEmpty ? "(空)" : fin}');
  stdout.writeln('cut判定     ${cut.isEmpty ? "完整" : cut}');
  stdout.writeln('思维链字数  ${reasoning.length}（模型真的在思考才算数，不靠估算）');
  stdout.writeln('帧数        $frames');
  stdout.writeln('首字        ${ttfb < 0 ? "-" : "${(ttfb / 1000).toStringAsFixed(1)}s"}');
  stdout.writeln('总耗时      ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');
  if (u != null) {
    stdout.writeln('usage       in=${u.input} out=${u.output} cached=${u.cached}');
    final sec = sw.elapsedMilliseconds / 1000.0;
    if (sec > 0) {
      stdout.writeln('出字速度    ${(text.length / sec).toStringAsFixed(1)} 字/秒');
    }
  }
  stdout.writeln('');
  stdout.writeln('--- 开头 120 字 ---');
  stdout.writeln(text.length > 120 ? text.substring(0, 120) : text);
  stdout.writeln('--- 结尾 200 字 ---');
  stdout.writeln(text.length > 200 ? text.substring(text.length - 200) : text);

  final out = File('${Paths.home}/longform_probe.json');
  try {
    out.writeAsStringSync(jsonEncode({
      'model': modelRef,
      'target': target,
      'chars': text.length,
      'finish': fin,
      'cut': cut,
      'reasoning_chars': reasoning.length,
      'ttfb_ms': ttfb,
      'elapsed_ms': sw.elapsedMilliseconds,
      'usage': u == null
          ? null
          : {'in': u.input, 'out': u.output, 'cached': u.cached},
      'head': text.length > 300 ? text.substring(0, 300) : text,
      'tail': text.length > 300 ? text.substring(text.length - 300) : text,
    }));
    stdout.writeln('\n结果已落盘 ${out.path}');
  } catch (e) {
    stderr.writeln('落盘失败 $e');
  }
}
