/// 写作意图路由：**先判这一步该走哪条路，再决定花多少钱**。
///
/// 为什么必须有这一层：实测一次「改开头」跑成 69 步 / 108 次工具调用 / 575 秒，
/// 其中 57 步是模型在跟自己确认「改哪儿、改完没有」。这类活根本不需要工具循环 ——
/// 定位是程序的事，改写是一次调用的事。
///
/// 判据只取指令字面，**不调用模型**：
///   1. 是问句 → chat（走老 agent，别乱写）
///   2. 有改动词 + 认得出章号 → edit
///   3. 有写动词 → write
///   4. 其余 → chat
///
/// 判不准一律落回 chat：老路最多是慢，判错会写坏正文。
library;

import 'models.dart';
import 'store_api.dart';
import 'run_ledger.dart' show chaptersInInstruction;

class WriteIntent {
  const WriteIntent(
    this.kind, {
    this.chapters = const [],
    this.targetChars = 0,
    this.where = '',
    this.why = '',
    this.chapterNumber = 0,
    this.mode = 'fill',
    this.goal = '',
    List<int>? wantedNumbers,
  }) : wantedNumbers = wantedNumbers ?? const <int>[];

  /// write / edit / chat
  final String kind;

  /// 指令里点到的章（按书内顺序）。空表示没点名。
  final List<String> chapters;

  /// 目标字数，0 表示用户没说
  final int targetChars;

  /// edit 的落点：head / tail / all
  final String where;

  /// 判定依据，写进日志，事后能回答「为什么这条走了新路」
  final String why;

  /// 指令里点到的第一个章号（数字）。**不要求这章已经存在** ——
  /// 「写第三章」在这本书只有两章时，章号解析不出来，但那正是最常见的情形。
  final int chapterNumber;

  /// 'fill' = 只补空章（已有正文跳过）；'rewrite' = 用户明说要重写，覆盖。
  /// **这是 agent 理解用户意图后的决定，不是正则猜出来的** ——
  /// 「重新写1-5章」填 rewrite，写手才会真的重来。
  final String mode;

  /// 用户原话里的全部写作要求（风格 / 尺度 / 节奏 / 不要偷懒…）。
  /// 一字不漏传到写作 brief —— 这是写手唯一能看到"要改成什么样"的地方。
  final String goal;

  /// 批量写章时的目标章号（1 起）。非空 = 一次写多章，走批量流水线。
  /// **不存章 id**：章可能还不存在，由执行层按书内现状解析。
  final List<int> wantedNumbers;

  bool get isBatch => wantedNumbers.length > 1;
  bool get isWrite => kind == 'write';
  bool get isEdit => kind == 'edit';
  bool get isChat => kind == 'chat';

  Map<String, Object?> toJson() => {
        'kind': kind,
        'chapters': chapters,
        'chars': targetChars,
        'where': where,
        'why': why,
        'n': chapterNumber,
        'wanted': wantedNumbers,
        'mode': mode,
        'goal': goal,
      };
}

/// 改动词。「重写」归这里 —— 整章替换比"另写一章"更接近用户的意图。
final _editVerbs = RegExp(
  r'改成|换成|改为|替换成|润色|润饰|重写|改写|删掉|删除|去掉|拿掉|插入|加一段|补一句|'
  r'改一下|修改|调整一下|换成以|'
  // 实测出现过的错别字：「损色下第11章」—— 不认它就落到 chat，比误判成写安全
  r'损色|润色下|改色',
);

/// 写动词。**必须收得极窄**。
///
/// 「写」这个字单独出现时不足以判定 —— 实测「使其**描写**更生动」被判成
/// 「写第 11 章」，于是在原文后面追加了 4000 字（2026-11-18）。
/// 误判成 write 的代价最大：它会往正文里加内容，而 edit 最多是改坏一段。
/// 所以只认后面直接带宾语的形态。
final _writeVerbs = RegExp(
  r'续写|接着写|往下写|继续写|接着往下写|写成|仿写|补完|补全|起草|开写|'
  r'写一章|写一段|写个开头|写正文|'
  r'写第\s*[0-9一二三四五六七八九十百]{1,4}\s*章',
);

/// 问句：带这些词或问号，就不是让我们动笔。
final _question = RegExp(r'为什么|怎么|是否|是不是|有没有|什么|哪|多少|吗[？?]?$');
final _endsQuestion = RegExp(r'[？?]\s*$');

/// `8000 字` / `八千字` / `一万二千字`
int _charsIn(String text) {
  final m = RegExp(r'(\d[\d,]*)\s*字').firstMatch(text);
  if (m != null) {
    final n = int.tryParse(m.group(1)!.replaceAll(',', ''));
    if (n != null && n > 0) return n;
  }
  final cn = RegExp(r'([一二三四五六七八九十百千万]{1,6})\s*字').firstMatch(text);
  if (cn == null) return 0;
  return _cnToInt(cn.group(1)!) ?? 0;
}

int? _cnToInt(String s) {
  const d = {'一': 1, '二': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
  var total = 0;
  var section = 0;
  var num = 0;
  for (final ch in s.split('')) {
    if (d.containsKey(ch)) {
      num = d[ch]!;
    } else if (ch == '十') {
      section += (num == 0 ? 1 : num) * 10;
      num = 0;
    } else if (ch == '百') {
      section += (num == 0 ? 1 : num) * 100;
      num = 0;
    } else if (ch == '千') {
      section += (num == 0 ? 1 : num) * 1000;
      num = 0;
    } else if (ch == '万') {
      total += (section + num) * 10000;
      section = 0;
      num = 0;
    }
  }
  final v = total + section + num;
  return v <= 0 ? null : v;
}

String _whereIn(String text) {
  if (RegExp(r'开头|开篇|第一段|前面|起始').hasMatch(text)) return 'head';
  if (RegExp(r'结尾|末尾|最后一段|收尾').hasMatch(text)) return 'tail';
  return 'all';
}

/// 取指令里第一个章号（**不管这章存不存在**）。中文数字与阿拉伯都认。
int _chapterNum(String text) {
  final ar = RegExp(r'第\s*(\d{1,4})\s*章').firstMatch(text);
  if (ar != null) return int.tryParse(ar.group(1)!) ?? 0;
  final ch = RegExp(r'ch\s*[-_]?\s*(\d{1,4})', caseSensitive: false).firstMatch(text);
  if (ch != null) return int.tryParse(ch.group(1)!) ?? 0;
  final cn = RegExp(r'第\s*([一二三四五六七八九十百零〇两]{1,6})\s*章').firstMatch(text);
  if (cn != null) return _cnToInt(cn.group(1)!) ?? 0;
  return 0;
}

/// 认章号。`chaptersInInstruction` 只认阿拉伯数字（`第2章` / `ch002`），
/// 但人写的是「第二章」—— 实测四条改稿指令全部因此落到 chat。
/// 这里补上中文数字，并且**保持书内顺序**（不能按指令里的出现顺序）。
List<String> _chaptersIn(Project book, String text) {
  final found = <String>{...chaptersInInstruction(book.chapters, text)};

  // 章号 → id（与 run_ledger 同口径：取 id 里第一段数字）
  final byNum = <int, String>{};
  for (final c in book.chapters) {
    final m = RegExp(r'\d+').firstMatch(c.id);
    final n = m == null ? null : int.tryParse(m.group(0)!);
    if (n != null) byNum.putIfAbsent(n, () => c.id);
  }
  for (final m in RegExp(r'第\s*([一二三四五六七八九十百零〇两]{1,6})\s*章')
      .allMatches(text)) {
    final n = _cnToInt(m.group(1)!);
    final id = n == null ? null : byNum[n];
    if (id != null) found.add(id);
  }
  return [
    for (final c in book.chapters)
      if (found.contains(c.id)) c.id
  ];
}

/// 「都说了第二章开头是以…开始」这种**描述期望状态**的话，实际就是改稿指令，
/// 但它没有任何改动词。判据收紧到「开头/结尾」+「是/以/应该/要」，
/// 免得把「开头写得不错」也当成重写。
final _implicitEdit =
    RegExp(r'(开头|结尾|开篇|末尾)[^。！？]{0,12}(是以|是以|是|应该|要以|改成|写成)');

/// 判一次。纯函数，不碰磁盘，方便单测。
WriteIntent classifyWrite({
  required Project book,
  required String instruction,
  String chapterId = '',
}) {
  final text = instruction.trim();
  if (text.isEmpty) {
    return const WriteIntent('chat', why: '空指令');
  }
  final chapters = _chaptersIn(book, text);
  final chars = _charsIn(text);

  // 问句优先：'第三章那个配角叫什么' / '为什么这里要这样写' 都不该动笔
  if (_endsQuestion.hasMatch(text) || _question.hasMatch(text)) {
    return WriteIntent('chat', chapters: chapters, why: '问句');
  }

  final editHit = _editVerbs.firstMatch(text)?.group(0);
  final writeHit = _writeVerbs.firstMatch(text)?.group(0);

  // 改动词 + 认得出章号 = 局部改。找不到章号就落 chat：
  // 「润色一下」不知道润哪章，猜错就是改坏别人的正文。
  if (editHit != null && chapters.isNotEmpty) {
    return WriteIntent('edit',
        chapters: chapters, targetChars: chars, where: _whereIn(text),
        chapterNumber: _chapterNum(text), why: '改动词「$editHit」+ 章号');
  }
  // 没有改动词，但描述的是「开头/结尾应该是…」—— 这就是改稿指令
  final implicit = _implicitEdit.firstMatch(text);
  if (implicit != null && chapters.isNotEmpty) {
    return WriteIntent('edit',
        chapters: chapters, targetChars: chars, where: _whereIn(text),
        why: '描述期望状态「${implicit.group(0)}」+ 章号');
  }
  if (editHit != null && chapters.isEmpty && chapterId.isNotEmpty) {
    return WriteIntent('edit',
        chapters: [chapterId], targetChars: chars, where: _whereIn(text),
        why: '改动词「$editHit」+ 当前章');
  }

  if (writeHit != null) {
    return WriteIntent('write',
        chapters: chapters, targetChars: chars,
        why: '写动词「$writeHit」${chapters.isEmpty ? '（未点名章）' : ''}');
  }

  final num = _chapterNum(text);

  // 只有章号 + 字数、没有任何可识别动词：「第二章 8000 字」这种省略句。
  // 以前这里按 write 处理，但写意图判错的代价是往正文里追加内容，
  // 所以现在落到 chat 交回老 agent —— 它至少会先问、先看，不会直接写。
  if ((chapters.isNotEmpty || num > 0) && chars >= 500) {
    return WriteIntent('chat', chapters: chapters, targetChars: chars,
        chapterNumber: num, why: '有章号/字数但没有可识别的写改动词');
  }

  return WriteIntent('chat', chapters: chapters,
      chapterNumber: num, why: '没有可判定的写/改动词');
}

/// 「写1-5章正文 / 写第1到3章 / 写一到五章」这类**批量写作**指令。
///
/// 为什么必须有：`planWrite` 的 action 只有单章那五种，模型读到「写1-5章」
/// 无处安放，只能判成 chat —— 于是 5 章书进了老 agent 循环，实测
/// 147 步 / 806 万输入 token / 两次重复执行（2026-11-20）。
/// 批量写作的**章号与字数都是字面可解析的**，不需要模型理解，
/// 用规则挡住才不会被模型的 action 枚举卡住。
({int from, int to, int chars})? batchWriteRange(String text) {
  final t = text.trim();
  // 问句不算：「第1-5章讲了什么」
  if (_endsQuestion.hasMatch(t) || _question.hasMatch(t)) return null;
  // 必须有写动作；单独一个「1-5章」不是写作指令
  if (!RegExp(r'写|起草|续|正文').hasMatch(t)) return null;

  int? from;
  int? to;
  final ar = RegExp(r'第?\s*(\d{1,3})\s*[-–—~至到]\s*(\d{1,3})\s*章')
      .firstMatch(t);
  if (ar != null) {
    from = int.tryParse(ar.group(1)!);
    to = int.tryParse(ar.group(2)!);
  } else {
    final cn = RegExp(r'(?:写|续写|开始写)\s*([一二三四五六七八九十]{1,3})'
            r'\s*[-–—~至到]\s*([一二三四五六七八九十]{1,3})\s*章')
        .firstMatch(t);
    if (cn != null) {
      from = _cnToInt(cn.group(1)!);
      to = _cnToInt(cn.group(2)!);
    }
  }
  if (from == null || to == null || from < 1 || to < from || to - from > 29) {
    return null;
  }
  return (from: from, to: to, chars: _charsIn(t));
}

/// 按章号找 id；书里还没有就建一章。**不猜标题外的结构**（顺序/卷由 store 决定）。
String chapterIdForNumber(StoreApi store, String pid, int n) {
  final book = store.get(pid);
  if (book != null) {
    for (final c in book.chapters) {
      final m = RegExp(r'\d+').firstMatch(c.id);
      if (m != null && int.tryParse(m.group(0)!) == n) return c.id;
    }
  }
  return store.addChapter(pid, '第 $n 章').id;
}
