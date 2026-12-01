// 工具面**真的进到请求体里**了吗 —— 假模型抓一次真实请求看。
//
// `bin/surface_test.dart` 验的是 `surfaceFor()` 的返回值；
// 这里验的是那条返回值有没有被 agent 真正用上去（含计划板的单独注入）。
// 两个都过才算接通：只测纯函数，很可能"面算对了但没传"。
//
// 跑法：dart run tool/verify_surface_flow.dart
import 'dart:io';

import '../lib/src/agent.dart';
import '../lib/src/llm.dart';
import '../lib/src/runtime.dart';
import '../lib/src/store.dart';
import '../lib/src/tools.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

/// 假模型：不产工具调用，只把**这一轮拿到的 tools** 记下来。
class FakeLlm extends LlmClient {
  FakeLlm() : super(registry: Registry(dirs: const [], keyDir: ''));

  final List<List<String>?> surfaces = [];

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
    surfaces.add(tools == null
        ? null
        : [
            for (final t in tools)
              '${((t['function'] as Map?) ?? const {})['name'] ?? ''}'
          ]);
    yield LlmDelta(text: '收到。');
    yield LlmDelta(reply: LlmReply(content: '<answer>收到。</answer>', finish: 'stop'));
  }
}

Future<void> main() async {
  final dir = Directory.systemTemp.createTempSync('surface_flow_');
  try {
    final store = ProjectStore(dir.path);
    final book = store.create('退婚', premise: '顾长庚被顾家退婚');
    final fake = FakeLlm();
    final tools = Tools(store, llm: fake);
    final agent = Agent(store: store, llm: fake, tools: tools);

    // ---- 1. 普通创作指令 → 导演面 ----
    final names = tools.surfaceFor('剧情太平了，重排一下');
    check('选面：非空（不是全量）', names != null);
    await for (final _ in agent.run(
      bookId: book.id,
      instruction: '剧情太平了，重排一下',
      toolNames: names,
    )) {}
    final sent = fake.surfaces.first;
    check('请求体带了 tools', sent != null && sent.isNotEmpty);
    final s = sent ?? const <String>[];
    check('请求体工具数 = 导演面（含计划板）', s.length == (names?.length ?? -1),
        '${s.length} vs ${names?.length}');
    check('请求体含两个子代理', s.contains('write_chapter') && s.contains('plan_plot'),
        s.join(','));
    check('请求体含计划板', s.contains('update_plan'));
    // 这两条是回归位：曾经只要传了工具面，delegate / digest 就被静默摘掉
    check('请求体含 delegate', s.contains('delegate'), s.join(','));
    check('请求体含 digest_chapters', s.contains('digest_chapters'));
    check('请求体不含 tts', !s.any((n) => n.startsWith('tts_')));
    check('请求体不含插画/文本专项',
        !s.contains('generate_illustration') && !s.contains('text_ops'));

    // ---- 2. 命中专项词 → 全量 ----
    fake.surfaces.clear();
    final all = tools.surfaceFor('把第一章做成有声书');
    check('选面：命中专项 → 全量（null）', all == null);
    await for (final _ in agent.run(
      bookId: book.id,
      instruction: '把第一章做成有声书',
      toolNames: all,
    )) {}
    final full = fake.surfaces.first ?? const <String>[];
    check('全量面含 tts_cast', full.contains('tts_cast'), '${full.length} 个');
    check('全量面含插画', full.contains('generate_illustration'));
    check('全量面比导演面大', full.length > s.length, '${full.length} vs ${s.length}');

    print('面大小：导演 ${s.length} · 全量 ${full.length}');
  } finally {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  if (_fails.isEmpty) {
    print('工具面接线：$_pass/$_pass 通过');
    exit(0);
  }
  print('工具面接线：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
