/// 写作工艺：**分段正文（beat）+ 二次润色（polish）**。
///
/// 为什么拆这两步 —— 见 `docs/XINGYUE_RESEARCH.md`：
/// 1. 单次解码 8000 字，中后段必然水、必然复读、必然滑向 AI 腔。按 2000 字一刻度切，
///    每段都重新拿到"具体要写什么"，质量密度是量级差异，不是微调。
/// 2. 生成和"洗 AI 味"是两件事。一次调用里既要内容又要语感，模型会牺牲前者。
///    拆成两趟，第二趟**只准改措辞、不准加信息**，长度浮动卡在 8%。
///
/// 这一层不碰 store、不碰 IO：只吃提示词仓库和 LlmClient，吐文本与事件。
/// 落库仍由 `WritePipeline` 负责 —— 工艺和交付分开，出问题能立刻定位是哪一层。
library;

import 'dart:async';

import 'agent.dart' show AgentEvent;
import 'llm.dart';
import 'prompt_store.dart';
import 'runtime.dart' show CancelToken;

/// 一段的任务书。
class Beat {
  Beat({
    required this.index,
    required this.count,
    required this.target,
    required this.points,
  });

  /// 1-based。
  final int index;
  final int count;
  final int target;

  /// 这一段该推进的剧情点（从章纲里切出来的）。
  final List<String> points;

  bool get isLast => index == count;
  bool get isFirst => index == 1;
}

/// 分段计划。
///
/// 段数按 `total / seg` 四舍五入，但**每段不得低于 [minSeg]** ——
/// 1500 字要切成两段会变成两段 750，反而不如一次写完。
List<Beat> planBeats(
  int total, {
  List<String> points = const [],
  int seg = 2000,
  int minSeg = 1200,
}) {
  if (total <= 0) return [Beat(index: 1, count: 1, target: 0, points: points)];
  var count = (total / seg).round();
  if (count < 1) count = 1;
  // 段太小没有意义：宁可少切一段，也不要切出 700 字的碎片
  while (count > 1 && total / count < minSeg) {
    count--;
  }
  final per = (total / count).round();
  final out = <Beat>[];
  for (var i = 0; i < count; i++) {
    // 最后一段吃掉余数，避免四舍五入丢字
    final target = i == count - 1 ? total - per * (count - 1) : per;
    out.add(
      Beat(
        index: i + 1,
        count: count,
        target: target,
        points: _slice(points, i, count),
      ),
    );
  }
  return out;
}

/// 把剧情点均分到各段。点数少于段数时，靠后的段拿空列表 —— 由提示词兜住。
List<String> _slice(List<String> points, int i, int n) {
  if (points.isEmpty) return const [];
  final per = (points.length / n).ceil();
  final from = i * per;
  if (from >= points.length) return const [];
  final to = (from + per) > points.length ? points.length : from + per;
  return points.sublist(from, to);
}

class BeatResult {
  BeatResult({required this.text, required this.segments, required this.reply});

  final String text;
  final int segments;
  final LlmReply? reply;
}

typedef Emit = void Function(String event, Map<String, Object?> data);

/// 按段生成整章。
///
/// 段与段之间只传递**上一段的最后 [carryChars] 字真实原文**，不传整段：
/// 传整段会让上下文线性膨胀，而衔接只需要最后几百字。
Future<BeatResult> draftByBeats({
  required LlmClient llm,
  required PromptStore prompts,
  required String modelRef,
  required String system,
  required List<Beat> beats,
  required String chapter,
  required String goal,
  required Map<String, String> blocks,
  required String instruction,

  /// 非空时用它当上下文基座（调用方装好的完整上下文包），只在末尾追加本段任务。
  ///
  /// 为什么需要：agent 那条路径的 brief 常常是"改这段"，靠的是人物卡、知识库、
  /// 前文这些块。只喂 `usr.craft.beat` 那六个变量会把它们全丢掉 ——
  /// 上下文一薄，写出来就和主代理不是一个级别（实测反馈正是这条）。
  String userBase = '',
  String style = '',
  String prevText = '',
  String prefsExtra = '',
  int carryChars = 800,
  double temperature = 0.85,
  String bookId = '',
  CancelToken? cancel,
  required Emit emit,
}) async {
  final buf = StringBuffer();
  var useTail = prevText;
  LlmReply? last;

  for (final b in beats) {
    if (cancel?.isCancelled ?? false) break;
    emit('sub_note', {
      'agent': 'drafter',
      'content': '第 ${b.index}/${b.count} 段 · ${b.target} 字',
    });

    final beatText = b.points.isEmpty
        ? '这一段按【本章要推进】的目标自行展开，只推进其中一件事，不要贪多。'
        : '本段要落实这几件事（按顺序，每件都要写到）：\n'
              '${b.points.map((p) => '- $p').join('\n')}';

    final tailNote = b.isLast
        ? '这是最后一段。把这一章收住：停在事件的一个断点上，'
              '不要总结、不要预告、不要写「欲知后事」。'
        : '这不是最后一段，后面还有内容。**不要收尾、不要给这一章做总结**，'
              '停在一个动作或一句对白上，让下一段能直接接下去。';

    final tail =
        '【本段任务】这是全章 ${beats.fold<int>(0, (n, x) => n + x.target)} 字里的'
        '第 ${b.index} / ${b.count} 段。本段写 ${b.target} 字，只写这一段，'
        '**不要收尾、不要总结**。\n\n$beatText\n\n$tailNote';
    final user = userBase.trim().isNotEmpty
        ? '${userBase.trim()}\n\n$tail'
        : prompts.fill('usr.craft.beat', {
            'chapter': chapter,
            'goal': goal,
            'premise': blocks['premise'] ?? '',
            'cast': blocks['characters'] ?? '',
            'facts': blocks['facts'] ?? '',
            'debts': blocks['debts'] ?? '',
            'instruction': instruction.isEmpty
                ? '（没有额外要求，按本章目标写）'
                : instruction,
            'style': style,
            'prev_text': useTail.trim().isEmpty ? '（这是本章开头，没有前文）' : useTail,
            'total': '${beats.fold<int>(0, (n, x) => n + x.target)}',
            'index': '${b.index}',
            'count': '${b.count}',
            'target': '${b.target}',
            'beats': beatText,
            'tail_note': tailNote,
          });

    // **先报一声「请求已发出」**。用户反馈「跑了 2 分钟一个 token 都没有，
    // 不知道是没发请求还是收不到」—— 根子就在这里：以前发出去了也不吭声，
    // 模型慢 (grok-4.7 实测有一次 237 秒) 时界面和「请求丢了」完全一个样。
    emit('sub_note', {
      'agent': 'drafter',
      'content': '已发出请求 · $modelRef · 第 ${b.index}/${b.count} 段 ${b.target} 字',
    });
    final seg = StringBuffer();
    var lastChunkAt = DateTime.now().millisecondsSinceEpoch;
    final startedAt = lastChunkAt;
    var gotChars = 0;
    // **递进式心跳**：15s → 30s → 60s → 120s …
    //
    // 以前是每 15 秒一条，首包一慢就刷屏 —— grok-4.7 实测首包 240s，
    // 15 条「已等待 Ns」把时间线糊满，反而看不清到哪一步了。
    // 现在只报 4 条就把 4 分钟覆盖完，等待越久间隔越大。
    var nextNoteSec = 15;
    final ticker = Timer.periodic(const Duration(seconds: 5), (t) {
      if (cancel?.isCancelled ?? false) {
        t.cancel();
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - lastChunkAt < 14000) return;
      final wait = (now - startedAt) ~/ 1000;
      if (wait < nextNoteSec) return;
      emit('sub_note', {
        'agent': 'drafter',
        'content': '已等待 ${wait}s · 收到 $gotChars 字 · 模型仍在思考',
      });
      nextNoteSec = wait * 2;
    });
    try {
      await for (final d in llm.stream(
        modelRef: modelRef,
        messages: [
          {
            'role': 'system',
            'content': prefsExtra.isEmpty ? system : '$system\n\n$prefsExtra',
          },
          {'role': 'user', 'content': user},
        ],
        caps: const ['chat', 'long_form'],
        // 思考和正文共享预算。原来给 `target * 2 + 12000`（5000 字 → 22000），
        // 模型会一路写到上限：usage.jsonl 里 grok-4.7 有两条 17k / 22k 输出 token
        // （约 2.5–3.4 万字），耗时 332s / 409s —— 生成速度本身正常（51 tok/s），
        // 纯粹是写得太多。收紧到「目标字数 × 1.6 + 3000」，5000 字给 11k，
        // 够正文 + 一段思考，又不会放任它写到三万字。
        maxTokens: ((b.target * 1.6).round() + 3000).clamp(4000, 24000),
        temperature: temperature,
        purpose: 'craft.beat',
        bookId: bookId,
        cancel: cancel,
      )) {
        // **思维链也要转发**。写作模型经常先想二三十秒再吐第一个字，
        // 不转发的话界面上就是「运行很久没有一点内容」—— 用户无法区分
        // 「在思考」和「卡死了」。
        if (d.reasoning.isNotEmpty || d.text.isNotEmpty) {
          lastChunkAt = DateTime.now().millisecondsSinceEpoch;
        }
        if (d.reasoning.isNotEmpty) {
          emit('sub_reasoning', {'agent': 'drafter', 'content': d.reasoning});
        }
        if (d.text.isNotEmpty) {
          seg.write(d.text);
          gotChars += d.text.length;
          emit('sub_delta', {'agent': 'drafter', 'content': d.text});
        }
        if (d.reply != null) last = d.reply;
        if (d.error != null) {
          emit('error', {'message': d.error!.message});
          ticker.cancel();
          return BeatResult(
            text: buf.toString(),
            segments: b.index,
            reply: last,
          );
        }
      }
    } finally {
      ticker.cancel();
    }

    final t = seg.toString().trim();
    if (t.isEmpty) continue;
    if (buf.isNotEmpty) buf.write('\n\n');
    buf.write(t);
    // 下一段的接续点：只看最后几百字，但必须是**真实原文**
    useTail = t.length <= carryChars ? t : t.substring(t.length - carryChars);
  }

  return BeatResult(text: buf.toString(), segments: beats.length, reply: last);
}

/// 二次润色：只改措辞和节奏，**不许加信息**。
///
/// 返回 null 表示这次不该采用（空、或长度跑偏太多）——调用方保留原文。
/// 宁可不润，也不能把正文改坏。
///
/// **长度护栏是非对称的**：允许缩到 80%，只允许长 6%。
///
/// 这个数字是实测出来的，不是拍的：
/// - 对称的 ±8% → 直接翻车。清理 AI 腔必然删空洞形容（「仿佛凝固了一般」整句都是水），
///   模型交回 87% 被判"跑偏"整段丢弃，等于把最该清洗的都保下来了。
/// - 88% → 仍然挡住一次**教科书级**的正确润色：把 80 字的
///   「不禁涌起一阵酸涩/仿佛有什么东西裂开/呼吸变得沉重/往事似乎全都回来了/眼中闪过一丝」
///   换成了 24 字的「他没应声。喉咙里堵着，他咽了一下，咽不下去。」—— 整体 83%。
/// - 80% 是下限：再少就说明它在砍情节，不是在删水。
/// 反过来"变长"必须卡死到 6%：变长就意味着它在往里加东西，那不是润色。
Future<String?> polish({
  required LlmClient llm,
  required PromptStore prompts,
  required String modelRef,
  required String text,
  String bookId = '',
  CancelToken? cancel,
  double minRatio = 0.80,
  double maxRatio = 1.06,
}) async {
  if (text.trim().length < 200) return null;
  final buf = StringBuffer();
  await for (final d in llm.stream(
    modelRef: modelRef,
    messages: [
      {'role': 'system', 'content': prompts.get('sys.craft.polish')},
      {
        'role': 'user',
        'content': prompts.fill('usr.craft.polish', {'text': text}),
      },
    ],
    // 润色不该「续写」，预算卡在原文 1.4 倍就够，省下的都是不该花的
    maxTokens: (text.length * 1.4).round() + 2000,
    temperature: 0.55,
    purpose: 'craft.polish',
    bookId: bookId,
    cancel: cancel,
  )) {
    if (d.text.isNotEmpty) buf.write(d.text);
    if (d.error != null) return null;
  }
  final out = buf.toString().trim();
  if (out.isEmpty) return null;
  // 长度护栏：缩过头说明砍了情节，长过头说明它在扩写，两种都不要
  final ratio = out.length / text.length;
  if (ratio < minRatio || ratio > maxRatio) return null;
  return out;
}

/// 给 UI 用的一句话摘要。
String craftSummary(int segments, int polishedChars) {
  if (segments <= 1 && polishedChars == 0) return '单段生成';
  final p = polishedChars > 0 ? ' · 润色 ${polishedChars} 字' : '';
  return '$segments 段生成$p';
}

/// 分段事件（前端拿去画进度条）。放在这里而不是 pipeline，防止两边字段漂移。
AgentEvent beatEvent(int index, int count, int target) => AgentEvent(
  'sub_note',
  {'agent': 'drafter', 'content': '第 $index/$count 段 · $target 字'},
);

/// 从一句自然语言里认出目标字数，认不出用 [fallback]。
///
/// 只认「8000 字」「8 千字」「1.5 万字」这类显式说法。**不去猜"写长一点"** ——
/// 猜错的代价是把短章切成碎片，每段都写不完整。
int charsFromBrief(String text, {int fallback = 3200}) {
  var best = 0;
  for (final m in RegExp(r'(\d+(?:\.\d+)?)\s*([万千])?\s*字').allMatches(text)) {
    final n = double.tryParse(m.group(1) ?? '') ?? 0;
    final unit = m.group(2) ?? '';
    final v = unit == '万'
        ? (n * 10000).round()
        : unit == '千'
        ? (n * 1000).round()
        : n.round();
    if (v > best) best = v;
  }
  return best > 0 ? best : fallback;
}
