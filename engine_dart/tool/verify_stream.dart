// 验证「委派写作时到底有没有 sub_delta」。
//
//   dart run tool/verify_stream.dart
//
// 用户反馈：面板里子代理卡片只有任务、没有流式输出，要等结束才一次性出现。
// 这里用假模型跑一次真实的 Agent.run，把事件序列打出来 ——
// 引擎到底发没发 sub_delta，一眼就能看出来，不用猜。
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

/// 按 purpose 分流的假客户端：
/// - 主模型第一轮吐一个 write_chapter 的 tool_call
/// - 写作模型（purpose = agent.draft）按段吐文本
/// - 审稿（craft.critic）返回一张干净的单子
class Scripted extends LlmClient {
  Scripted() : super(registry: Registry(dirs: const [], keyDir: ''));

  final List<String> purposes = [];

  @override
  Stream<LlmDelta> stream({
    String modelRef = '',
    required List<Map<String, Object?>> messages,
    List<String> caps = const ['chat'],
    double temperature = 0.7,
    int? maxTokens,
    String purpose = 'chat',
    String bookId = '',
    CancelToken? cancel,
    bool streamUsage = true,
    List<Map<String, Object?>>? tools,
    String skipModel = '',
  }) async* {
    purposes.add(purpose);
    if (purpose == 'agent.draft' || purpose == 'craft.beat') {
      // 分三块吐，模拟真流式：如果前端只收到一次，问题就不在这
      for (final piece in ['雨打在瓦上。', '他把伞收了。', '门没开。']) {
        yield LlmDelta(text: piece);
      }
      yield LlmDelta(reply: LlmReply(content: '', finish: 'stop'));
      return;
    }
    if (purpose == 'craft.critic') {
      yield LlmDelta(text: '总分：9/10　无问题。');
      yield LlmDelta(reply: LlmReply(content: '', finish: 'stop'));
      return;
    }
    if (purpose == 'craft.polish') {
      // 交回等长文本，避免被判长度跑偏
      yield LlmDelta(text: '雨打在瓦上。他把伞收了。门没开。');
      yield LlmDelta(reply: LlmReply(content: '', finish: 'stop'));
      return;
    }
    // 主模型
    final hasTool = messages.any((m) => '${m['role']}' == 'tool');
    if (!hasTool) {
      yield LlmDelta(reply: LlmReply(
        content: '',
        finish: 'tool_calls',
        toolCalls: [
          ToolCall(
            id: 'c1',
            name: 'write_chapter',
            arguments: jsonEncode({
              'chapter_id': 'ch001',
              'brief': '她进门，脱外套，不说话。约 800 字。',
            }),
          )
        ],
      ));
    } else {
      yield LlmDelta(text: '写好了。');
      yield LlmDelta(reply: LlmReply(content: '写好了。', finish: 'stop'));
    }
  }
}

Future<void> main() async {
  final home = Directory.systemTemp.createTempSync('snevol-stream-');
  final proj = Directory.systemTemp.createTempSync('snevol-stream-proj-');
  Paths.homeOverride = home.path;
  File('${home.path}/prefs.json').writeAsStringSync(jsonEncode({
    'agents': {'drafter': 'fake/drafter'},
  }));
  PromptStore.useDir('prompts/zh');

  final store = ProjectStoreV2(proj.path);
  final book = store.create('流式验证', premise: '雨夜。');
  final cid = store.addChapter(book.id, '第一章').id;
  store.writeChapter(book.id, cid, '先有一句。' * 20);

  final llm = Scripted();
  final agent = Agent(store: store, llm: llm);

  final seq = <String>[];
  final subDeltas = <String>[];
  await for (final ev in agent.run(
    bookId: book.id,
    instruction: '接着写一段',
    modelRef: 'fake/main',
    chapterId: cid,
  )) {
    seq.add(ev.type);
    if (ev.type == 'sub_delta') subDeltas.add('${ev.payload['content']}');
  }

  stdout.writeln('事件序列：');
  var last = '';
  var n = 0;
  for (final e in seq) {
    if (e == last) {
      n++;
    } else {
      if (last.isNotEmpty) stdout.writeln('  $last ×$n');
      last = e;
      n = 1;
    }
  }
  if (last.isNotEmpty) stdout.writeln('  $last ×$n');

  stdout.writeln('\nsub_delta 条数：${subDeltas.length}');
  stdout.writeln('拼起来：「${subDeltas.join()}」');
  stdout.writeln('调用 purpose：${llm.purposes.join(", ")}');

  final ok = subDeltas.length >= 3;
  stdout.writeln(ok
      ? '\n结论：引擎在流式发（3 块分 3 次），前端应能逐块收到。'
      : '\n结论：引擎只发了 ${subDeltas.length} 次 —— 流式在这里就断了。');

  try {
    home.deleteSync(recursive: true);
    proj.deleteSync(recursive: true);
  } catch (_) {}
  exit(ok ? 0 : 1);
}
