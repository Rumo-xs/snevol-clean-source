/// 写作意图理解：**把"用户到底要什么"交回给模型**。
///
/// 之前用正则判意图（`write_router.dart`），一句话里有个错别字就崩：
/// 用户打「损色下第11章」，路由认不出「润色」，又被「描**写**更生动」里的
/// 那个「写」带走，判成"追加一章"，往正文后头贴了 4000 字（2026-11-18）。
///
/// 正则能认关键词，认不了意思。所以这里换成一次**极轻的模型调用**：
/// 只输出一个 JSON（约 200 token），判断该做什么，然后由程序执行。
/// 代价是每轮多一次往返（约 3–8 秒），换来的是"听得懂人话"。
library;

import 'dart:convert';

import 'llm.dart';
import 'models.dart';
import 'prompt_store.dart';
import 'runtime.dart';
import 'write_router.dart';

class WritePlan {
  const WritePlan({
    this.action = 'chat',
    this.chapter = '',
    this.scope = 'none',
    this.targetChars = 0,
    this.goal = '',
    this.keep = const [],
    this.mode = 'fill',
    List<int>? chapterNumbers,
  })  : chapterNumbers = chapterNumbers ?? const <int>[];

  /// rewrite_chapter / rewrite_section / continue_chapter / new_chapter / chat
  final String action;
  final String chapter;

  /// all / head / tail / none
  final String scope;
  final int targetChars;
  final String goal;
  final List<String> keep;

  /// agent 的判断：fill（补空章）/ rewrite（推翻重写）/ continue。
  final String mode;

  /// write_batch 时要写的章号（1 起，可跳号）。**存数字不存章 id** ——
  /// 章可能还不存在，id 得由执行层按书内现状解析/创建。
  final List<int> chapterNumbers;

  bool get isBatch => action == 'write_batch';
  bool get isChat => action == 'chat';
  bool get isEdit => action.startsWith('rewrite');
  bool get isWrite => action == 'continue_chapter' || action == 'new_chapter';

  /// 摘要给面板看：用户要知道"它理解成了什么"。
  String get summary {
    const cn = {
      'rewrite_chapter': '整章改写',
      'rewrite_section': '局部改写',
      'continue_chapter': '接着写',
      'new_chapter': '写新章',
      'chat': '不写，先回答',
      'write_batch': '批量写章',
    };
    final where = switch (scope) {
      'all' => '整章',
      'head' => '开头',
      'tail' => '结尾',
      _ => '',
    };
    return [
      cn[action] ?? action,
      if (chapter.isNotEmpty) chapter,
      if (where.isNotEmpty) where,
      if (chapterNumbers.isNotEmpty) '第 ${chapterNumbers.join('、')} 章',
      if (goal.isNotEmpty) goal,
    ].join(' · ');
  }

  /// 转成执行层用的结构。执行层只认 write/edit/chat，不关心语义。
  WriteIntent toIntent() {
    final n = int.tryParse(RegExp(r'\d+').firstMatch(chapter)?.group(0) ?? '');
    return switch (action) {
      'rewrite_chapter' => WriteIntent('edit',
          chapters: chapter.isEmpty ? const [] : [chapter],
          where: 'all',
          targetChars: targetChars,
          chapterNumber: n ?? 0,
          why: '理解：整章改写（$goal）'),
      'rewrite_section' => WriteIntent('edit',
          chapters: chapter.isEmpty ? const [] : [chapter],
          where: scope == 'tail' ? 'tail' : 'head',
          targetChars: targetChars,
          chapterNumber: n ?? 0,
          why: '理解：局部改写（$goal）'),
      'continue_chapter' => WriteIntent('write',
          chapters: chapter.isEmpty ? const [] : [chapter],
          targetChars: targetChars,
          chapterNumber: n ?? 0,
          why: '理解：接着写'),
      'new_chapter' => WriteIntent('write',
          targetChars: targetChars,
          chapterNumber: n ?? 0,
          why: '理解：写新章'),
      'write_batch' => WriteIntent('write',
          targetChars: targetChars,
          chapterNumber: chapterNumbers.isEmpty ? 0 : chapterNumbers.first,
          wantedNumbers: chapterNumbers,
          mode: mode,
          goal: goal,
          why: '理解：批量${mode == 'rewrite' ? '重写' : '写'}第 ${chapterNumbers.join('、')} 章'),
      _ => WriteIntent('chat', why: '理解：不是写作任务'),
    };
  }
}

/// 粗判：截断的 JSON（只有 { 没有 }）也算不合格。
bool _looksLikeJson(String t) {
  final a = t.indexOf('{');
  final b = t.lastIndexOf('}');
  return a >= 0 && b > a;
}

/// 一章一行，够模型认出就行。章太多时只给前后两截 ——
/// 470 章的书全列出来，prompt 会先被目录撑爆。
String _catalog(Project book) {
  final chs = book.ordered();
  if (chs.isEmpty) return '(这本书还没有章)';
  final head = chs.length <= 40 ? chs : chs.take(30).toList();
  final tail = chs.length <= 40 ? const <Chapter>[] : chs.skip(chs.length - 10);
  String line(Chapter c) =>
      '${c.id} ${c.display} · ${c.words} 字'
      '${c.summary.isEmpty ? '' : ' · ${c.summary.length > 30 ? c.summary.substring(0, 30) : c.summary}'}';
  return [
    for (final c in head) line(c),
    if (tail.isNotEmpty) '… 中间 ${chs.length - 40} 章略 …',
    for (final c in tail) line(c),
  ].join('\n');
}

/// 当前打开的章：给标题、字数、开头 300 字 ——
/// 模型靠这个判断「润色」还是「续写」（已有正文且完整 → 润色）。
String _current(Project book, String chapterId) {
  if (chapterId.isEmpty) return '(用户没有打开某一章)';
  final c = book.chapter(chapterId);
  if (c == null) return '(当前章 $chapterId 不在目录里)';
  final text = book.chapters.any((x) => x.id == chapterId)
      ? '${c.words} 字'
      : '空';
  return '${c.id} ${c.display} · $text · 摘要：${c.summary.isEmpty ? '(无)' : c.summary}';
}

/// 跑一次理解。**解析失败一律当 chat** —— 宁可多问一句，也不能猜着改正文。
Future<WritePlan> planWrite({
  required LlmClient llm,
  required Project book,
  required String instruction,
  String chapterId = '',
  String modelRef = '',
  CancelToken? cancel,
}) async {
  final sys = PromptStore.instance.get('sys.write.plan');
  final user = PromptStore.instance
      .get('usr.write.plan')
      .replaceAll('{{instruction}}', instruction)
      .replaceAll('{{catalog}}', _catalog(book))
      .replaceAll('{{current}}', _current(book, chapterId));

  /// 一次判断。**失败重试一次**：实测「接着写第12章」那条因为输出被截断
  /// 拿不到 JSON，直接落 chat —— 而 chat 会退回老 agent 跑二十几轮，
  /// 代价比多问一次高得多。
  String? lastError;
  Future<String> ask(String extra) async {
    try {
      final (reply, _, _) = await llm.call(
        modelRef: modelRef,
        messages: [
          {'role': 'system', 'content': sys},
          {'role': 'user', 'content': extra.isEmpty ? user : '$user\n\n$extra'},
        ],
        caps: const ['chat'],
        temperature: 0.1,
        // **思考和 JSON 共享这个预算**：900 对推理型模型不够 ——
        // qodercn/qfmodel 会先吐几千字 reasoning，把正文挤成空串，
        // 于是 `_looksLikeJson` 永远 false、意图层落 chat、
        // 用户看到的就是"它没按要求写"（2026-11-22 实测）。
        // 意图判定的输出只有 ~200 token，多给的是思考空间，不增加成本。
        maxTokens: 6000,
        purpose: 'write.plan',
        bookId: book.id,
        cancel: cancel,
      );
      return reply.content;
    } catch (e) {
      lastError = '$e';
      return '';
    }
  }

  var raw = await ask('');
  if (!_looksLikeJson(raw)) {
    // 第二次把要求说死：只要 JSON，不要任何前置说明
    final again = await ask('只输出那个 JSON 对象本身，第一个字符必须是 {，'
        '不要写任何说明、不要代码块。');
    if (_looksLikeJson(again)) raw = again;
  }
  if (raw.isEmpty) {
    return WritePlan(
        action: 'chat',
        goal: lastError != null
            ? '理解层调用失败：$lastError'
            : '理解层没有返回 JSON（模型可能没听懂，或输出被截断）');
  }

  // 模型爱套 ```json 围栏，剥掉再找最外层花括号
  var t = raw.trim();
  final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(t);
  if (fence != null) t = fence.group(1)!.trim();
  final a = t.indexOf('{');
  final b = t.lastIndexOf('}');
  if (a < 0 || b <= a) {
    final head = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    return WritePlan(
        action: 'chat',
        goal: '理解结果不是 JSON：${head.length > 160 ? head.substring(0, 160) : head}');
  }
  Map<String, Object?> j;
  try {
    final v = jsonDecode(t.substring(a, b + 1));
    if (v is! Map) return const WritePlan(action: 'chat', goal: '理解结果不是对象');
    j = v.map((k, x) => MapEntry('$k', x));
  } catch (_) {
    return const WritePlan(action: 'chat', goal: '理解结果解析失败');
  }

  const allowed = {
    'rewrite_chapter', 'rewrite_section', 'continue_chapter', 'new_chapter',
    'write_batch', 'chat'
  };
  var action = '${j['action'] ?? 'chat'}'.trim();
  if (!allowed.contains(action)) action = 'chat';

  final chapter = '${j['chapter'] ?? ''}'.trim();
  // 章 id 必须在目录里；不在就当成 chat（除非是 new_chapter，那时本来就是新章）
  // write_batch 的章号走 `chapters` 数字数组，`chapter` 本来就该空着。
  // 模型偶尔会顺手填一个 `chapter`，**不能因此把整批打回 chat** ——
  // 那正是 806 万 token 事故里最容易复发的那一道闸门。
  if (chapter.isNotEmpty &&
      action != 'new_chapter' &&
      action != 'write_batch' &&
      book.chapter(chapter) == null) {
    return WritePlan(
        action: 'chat',
        chapter: chapter,
        goal: '理解指向了不存在的章 $chapter');
  }

  var chars = (j['target_chars'] as num?)?.toInt() ?? 0;
  if (chars < 500 || chars > 40000) chars = 0;

  // mode 由 agent 判断，不是正则猜的。用户明说"重新写"时必须拿到 rewrite。
  var mode = '${j['mode'] ?? 'fill'}'.trim().toLowerCase();
  if (!const {'fill', 'rewrite', 'continue'}.contains(mode)) mode = 'fill';
  // 双保险：即使模型漏填 mode，字面出现"重新写/重来/再写一遍"也判 rewrite。
  final goalText = '${j['goal'] ?? ''}';
  if (mode == 'fill' &&
      RegExp(r'重新写|重写|重来|再写一遍|重新来').hasMatch(goalText)) {
    mode = 'rewrite';
  }

  var scope = '${j['scope'] ?? 'none'}'.trim();
  if (!const {'all', 'head', 'tail', 'none'}.contains(scope)) scope = 'none';

  final keep = [
    for (final k in (j['keep'] as List?) ?? const []) '$k'.trim(),
  ].where((s) => s.isNotEmpty).toList();

  // 批量章号。模型可能给数字、给字符串、甚至给 `ch003` —— 只认 1-999 的整数，
  // 去重并排序；**认不出就整批作废落 chat**，绝不猜章号（猜错会写进别人的章）。
  final rawChapters = (j['chapters'] as List?) ?? const [];
  final nums = <int>{};
  for (final c in rawChapters) {
    final m = RegExp(r'\d+').firstMatch('$c');
    if (m == null) continue;
    final n = int.tryParse(m.group(0)!);
    if (n != null && n >= 1 && n <= 999) nums.add(n);
  }
  final chapterNumbers = nums.toList()..sort();
  if (action == 'write_batch' && chapterNumbers.length < 2) {
    return WritePlan(action: 'chat', goal: '批量写章没解析出至少两个章号');
  }

  return WritePlan(
    action: action,
    chapter: chapter,
    scope: scope,
    targetChars: chars,
    goal: '${j['goal'] ?? ''}'.trim(),
    keep: keep,
    mode: mode,
    chapterNumbers: action == 'write_batch' ? chapterNumbers : const [],
  );
}
