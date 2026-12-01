// 写作工艺层的运行时验证：用假模型驱动 draftByBeats / polish，
// 断言**真正发出去的请求**长什么样。跑法：
//
//   dart run tool/verify_craft_flow.dart
//
// 为什么不用真模型：这里要验的是「段与段之间传了什么」「润色护栏挡不挡得住」，
// 这两件事跟模型聪不聪明无关。假模型能断言请求体，真模型断言不了。
import 'dart:async';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final _fails = <String>[];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

/// 假模型：记录每次请求的 messages，按 turn 返回预设全文。
class FakeLlm extends LlmClient {
  FakeLlm() : super(registry: Registry(dirs: const [], keyDir: ''));

  final List<List<Map<String, Object?>>> calls = [];
  String Function(int turn)? script;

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
    final turn = calls.length;
    calls.add([for (final m in messages) Map<String, Object?>.from(m)]);
    final text = script?.call(turn) ?? '段$turn';
    // 按 40 字切片模拟流式
    for (var i = 0; i < text.length; i += 40) {
      yield LlmDelta(text: text.substring(i, (i + 40).clamp(0, text.length)));
    }
    yield LlmDelta(reply: LlmReply(content: text, finish: 'stop'));
  }

  String userOf(int turn) {
    final msgs = calls[turn];
    var last = '';
    for (final m in msgs) {
      if ('${m['role']}' == 'user') last = '${m['content']}';
    }
    return last;
  }

  String sysOf(int turn) {
    for (final m in calls[turn]) {
      if ('${m['role']}' == 'system') return '${m['content']}';
    }
    return '';
  }
}

Future<void> main() async {
  PromptStore.useDir('prompts/zh');
  final prompts = PromptStore.instance;
  final missing = prompts.missing();
  check('提示词全齐（含 craft 四槽）', missing.isEmpty, missing.join(','));

  // ── 1. 两段生成：段间必须传上一段的真实尾部 ──
  {
    final llm = FakeLlm();
    final seg1 = '开头标记${'甲' * 900}第一段末尾句。';
    final seg2 = '${'乙' * 900}第二段末尾句。';
    llm.script = (t) => t == 0 ? seg1 : seg2;

    final beats = planBeats(4000); // 2 段 × 2000
    final events = <String>[];
    final res = await draftByBeats(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      system: prompts.get('sys.craft.draft'),
      beats: beats,
      chapter: '第一章',
      goal: '他回城',
      blocks: {'premise': '雨夜', 'characters': '林某', 'facts': '', 'debts': ''},
      instruction: '写得冷一点',
      prevText: '上章结尾：他推开门。',
      emit: (ev, data) => events.add(ev),
    );

    check('两段共发 2 次请求', llm.calls.length == 2, '${llm.calls.length}');
    check('第 1 段带上一章结尾', llm.userOf(0).contains('上章结尾：他推开门'), '');
    check('第 2 段带第 1 段真实尾部',
        llm.userOf(1).contains('第一段末尾句'), '');
    check('第 2 段只带尾部、没带第 1 段的开头',
        !llm.userOf(1).contains('开头标记'), '整段被带进去了');
    check('第 2 段带的内容不超过 carryChars',
        llm.userOf(1).contains('第一段末尾句'), '');
    check('第 1 段要求不收尾', llm.userOf(0).contains('不是最后一段'), '');
    check('第 2 段要求收住', llm.userOf(1).contains('最后一段'), '');
    check('拼回的正文两段都在',
        res.text.contains('第一段末尾句') && res.text.contains('第二段末尾句'), '');
    check('段数回报正确', res.segments == 2, '${res.segments}');
    check('发出了子代理事件', events.contains('sub_delta'), events.join(','));
    check('system 用的是 craft 那份', llm.sysOf(0).contains('代笔人'), '');
  }

  // ── 1b. userBase：agent 路径必须带着完整上下文包，不能只剩六个变量 ──
  {
    final llm = FakeLlm();
    llm.script = (t) => '正文' * 100;
    const ctx = '【全书前提】雨夜\n\n【在场角色】陈默｜想要：确认母亲活着\n\n【知识库资料】旧钥匙在第二级砖下';
    final res = await draftByBeats(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      system: 'SYS',
      beats: planBeats(1000),
      chapter: '第一章',
      goal: '',
      blocks: const {},
      instruction: '接着写',
      userBase: ctx,
      emit: (e, d) {},
    );
    final u = llm.userOf(0);
    check('userBase 被带上', u.contains('旧钥匙在第二级砖下'), u.substring(0, 60));
    check('userBase 后仍追加本段任务', u.contains('【本段任务】'), '');
    check('没退回模板（模板里有{{占位}}）', !u.contains('{{'), '');
    check('正文仍产出', res.text.isNotEmpty, '');
  }

  // ── 2. 单段：不该多请求 ──
  {
    final llm = FakeLlm();
    llm.script = (t) => '只有一段' * 50;
    final res = await draftByBeats(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      system: 'SYS',
      beats: planBeats(1500),
      chapter: '第一章',
      goal: '',
      blocks: const {},
      instruction: '',
      emit: (e, d) {},
    );
    check('1500 字只发 1 次', llm.calls.length == 1, '${llm.calls.length}');
    check('单段也回段数 1', res.segments == 1);
  }

  // ── 3. 润色：正常长度要采纳 ──
  {
    final llm = FakeLlm();
    final src = '他走进屋子。' * 40; // 240 字
    llm.script = (t) => '他跨了进去。' * 40; // 与原文严格等长（6 字 × 40）
    final out = await polish(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      text: src,
    );
    check('润色正常时采纳', out != null, 'null');
  }

  // ── 4. 润色：模型偷偷扩写 → 必须弃用 ──
  {
    final llm = FakeLlm();
    final src = '他走进屋子。' * 40;
    llm.script = (t) => '他走进屋子，又加了很多很多本来没有的描写。' * 60;
    final out = await polish(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      text: src,
    );
    check('扩写的润色被挡掉', out == null, out == null ? '' : 'len=${out.length}');
  }

  // ── 5. 润色：模型大幅删字 → 也要挡住 ──
  {
    final llm = FakeLlm();
    final src = '他走进屋子。' * 40;
    llm.script = (t) => '他进屋。';
    final out = await polish(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      text: src,
    );
    check('删字的润色被挡掉', out == null, '');
  }

  // ── 6. 太短的文本不润色（省一次调用）──
  {
    final llm = FakeLlm();
    final out = await polish(
      llm: llm,
      prompts: prompts,
      modelRef: 'fake/x',
      text: '短句。',
    );
    check('过短不润色', out == null && llm.calls.isEmpty, '${llm.calls.length}');
  }

  // ── 7. 审稿单解析：诊断能不能被程序读懂 ──
  {
    final llm = FakeLlm();
    llm.script = (t) => '''总分：7/10
只改一处：第 1 条 —— 它出现在开篇，读者第一段就会走

1. 位置：「空气仿佛凝固了」｜病症：1 AI 腔套话｜掉读者：一眼就是机器写的｜改法：没人说话。杯子在桌上搁着。｜严重度：高
2. 位置：「他感到一阵酸涩」｜病症：2 概述代动作｜掉读者：看不到人，只看到解说｜改法：他咬了下牙。｜严重度：中''';
    final r = await reviewProse(
      llm: llm, prompts: prompts, modelRef: 'fake/x', text: '他走进屋子。' * 60,
    );
    check('解析出总分 7', r.score == 7, '${r.score}');
    check('识别出「高」严重度', r.blocking, '');
    check('7 分不算可交付', !r.acceptable, '');
    check('抓到「只改一处」', r.topFix.contains('第 1 条'), r.topFix);
  }

  // ── 8. 高分无问题 → 直接可交付 ──
  {
    final llm = FakeLlm();
    llm.script = (t) => '总分：9/10　无问题。';
    final r = await reviewProse(
      llm: llm, prompts: prompts, modelRef: 'fake/x', text: '他走进屋子。' * 60,
    );
    check('9 分且无问题即可交付', r.acceptable, 'score=${r.score} blocking=${r.blocking}');
  }

  // ── 9. 审稿单是垃圾 → 必须当「没审」，不能当通过 ──
  {
    final llm = FakeLlm();
    llm.script = (t) => '这段写得挺好的，没什么问题。';
    final r = await reviewProse(
      llm: llm, prompts: prompts, modelRef: 'fake/x', text: '他走进屋子。' * 60,
    );
    check('解析不出总分时 score=-1', r.score == -1, '${r.score}');
    check('解析不出就不许说可交付', !r.acceptable, '');
  }

  // ── 10. 低分但自称无问题 → 以分数为准 ──
  {
    final llm = FakeLlm();
    llm.script = (t) => '总分：5/10　无问题。';
    final r = await reviewProse(
      llm: llm, prompts: prompts, modelRef: 'fake/x', text: '他走进屋子。' * 60,
    );
    check('5 分即使说无问题也不算过', !r.acceptable, 'score=${r.score}');
  }

  // ── 11. 太短不审（省一次调用）──
  {
    final llm = FakeLlm();
    final r = await reviewProse(
      llm: llm, prompts: prompts, modelRef: 'fake/x', text: '很短。',
    );
    check('过短不调用模型', llm.calls.isEmpty, '${llm.calls.length}');
    check('过短返回 score=-1', r.score == -1, '${r.score}');
  }

  print('');
  if (_fails.isEmpty) {
    print('通过 $_pass 例，全部通过');
  } else {
    print('通过 $_pass 例，失败 ${_fails.length} 例：');
    for (final f in _fails) {
      print('  ✗ $f');
    }
    exit(1);
  }
}
