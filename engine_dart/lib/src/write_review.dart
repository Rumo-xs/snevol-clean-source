/// 审稿：**诊断**，不是治疗。
///
/// 与 `write_craft.polish` 分工明确 —— polish 直接改字（程序外挂的一道工序），
/// 这里只说哪里不行、这一句该怎么改，改不改由调用方决定。
///
/// 为什么要这一层：只给 agent 一个"润色"动作，它不知道自己哪里写得差，
/// 于是干净的稿子也照样被改一遍，已经对的句子反而被改坏。诊断能力是判断力的前提。
library;

import 'dart:async';

import 'llm.dart';
import 'prompt_store.dart';
import 'runtime.dart' show CancelToken;

// ---------------------------------------------------------------- 审稿

/// 审稿结果。
class ReviewResult {
  ReviewResult({
    required this.raw,
    required this.score,
    required this.blocking,
    required this.topFix,
  });

  /// 原始审稿单（给模型看）
  final String raw;

  /// 总分 0–10。解析不出就是 -1。
  final int score;

  /// 有没有「高」严重度条目。程序能判的就不让模型再猜。
  final bool blocking;

  /// 「如果只改一处」指的是哪条（没有就是空串）
  final String topFix;

  /// 够不够格直接交付。7 分以上且没有「高」严重度，就不再折腾。
  ///
  /// 门槛是实测定的：同一模型给「通篇 AI 腔」打 2/10、给
  /// 「短句+具体动作」的干净样本打 6/10，且后者被指出的三条确实是真问题
  /// （对话同腔、连续问答不动、每段同一个短镜头收尾）。
  /// 定 8 分等于每次都要改一轮；定 7 分只让真有硬伤的稿子进返工。
  bool get acceptable => score >= 7 && !blocking;

  Map<String, Object?> toJson() => {
        'score': score,
        'blocking': blocking,
        'acceptable': acceptable,
        'top_fix': topFix,
        'raw': raw,
      };
}

/// 审稿：按「八类病症」出一张退稿单。
///
/// 与 [polish] 的区别 —— 这是**诊断**，不是治疗：
/// polish 直接改字，reviewProse 只说哪里不行、怎么改一句，改不改、怎么改由调用方决定。
/// agent 需要的是后者：它得先知道差在哪，才谈得上「让自己写得更好」。
Future<ReviewResult> reviewProse({
  required LlmClient llm,
  required PromptStore prompts,
  required String modelRef,
  required String text,
  String style = '',
  String bookId = '',
  CancelToken? cancel,
  int maxChars = 12000,
}) async {
  final body = text.trim();
  if (body.length < 200) {
    return ReviewResult(raw: '太短，不审。', score: -1, blocking: false, topFix: '');
  }
  // 超长时保头去尾：开头决定读者走不走，结尾决定他骂不骂。
  // 中间塌了往往整段都塌，抽查意义不大，截断比硬塞更省 token。
  final sample = body.length <= maxChars
      ? body
      : '${body.substring(0, maxChars - 2500)}\n\n……（中段省略 ${body.length - maxChars} 字）……\n\n'
          '${body.substring(body.length - 2500)}';

  final buf = StringBuffer();
  await for (final d in llm.stream(
    modelRef: modelRef,
    messages: [
      {'role': 'system', 'content': prompts.get('sys.craft.critic')},
      {
        'role': 'user',
        'content': prompts.fill('usr.craft.critic', {'text': sample, 'style': style})
      },
    ],
    // 审稿是判断，不是创作：温度压低，别让它自己发挥
    temperature: 0.25,
    maxTokens: 4000,
    purpose: 'craft.critic',
    bookId: bookId,
    cancel: cancel,
  )) {
    if (d.text.isNotEmpty) buf.write(d.text);
    if (d.error != null) {
      return ReviewResult(
          raw: '审稿失败：${d.error!.message}', score: -1, blocking: false, topFix: '');
    }
  }
  final raw = buf.toString().trim();
  return _parseReview(raw);
}

/// 解析审稿单。**解析不出来不算通过** —— 宁可当没审，也不能当它说好。
ReviewResult _parseReview(String raw) {
  var score = -1;
  final m = RegExp(r'总分\s*[：:]\s*(\d{1,2})\s*(?:/\s*10)?').firstMatch(raw);
  if (m != null) {
    final v = int.tryParse(m.group(1) ?? '') ?? -1;
    if (v >= 0 && v <= 10) score = v;
  }
  final top = RegExp(r'只改一处\s*[：:]\s*([^\n]+)').firstMatch(raw);
  final topFix = top?.group(1)?.trim() ?? '';
  // 「无问题」只有在分数缺失或达线时才算数；分数低却说无问题，以前者为准
  final saysFine = raw.contains('无问题') && !RegExp(r'严重度\s*[：:]\s*高').hasMatch(raw);
  final blocking = !saysFine && RegExp(r'严重度\s*[：:]\s*高').hasMatch(raw);
  return ReviewResult(raw: raw, score: score, blocking: blocking, topFix: topFix);
}
