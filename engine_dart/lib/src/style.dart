/// 文风档案：把一本书「怎么写」量化成数字，供下一章参考。
///
/// **规格来自** Python 版 `engine/snevol/project/style.py`，**实现是重写的**。
/// 那版有四个具体缺陷，直接照抄会把 bug 一起搬过来：
///
/// 1. **tics 只在角色名恰好 3 个字时生效**。它用 4 字滑窗 + `len(w)-len(n)==1` 判断，
///    「林知夏站」抓得到，「陈屿站在」永远抓不到。两个字的名字在中文小说里极常见，
///    于是这套「句式模板检测」对一个正常取名的主角会静默地什么都不做。
/// 2. **停用词过滤太粗**：四字窗里只要有一个虚词就丢掉，而中文短语大多含虚词，
///    结果是剩下的全是碎片。
/// 3. **段落按单换行切**：段内有软换行时会把一段拆成几段，平均段长偏低。
/// 4. **只有平均句长，没有分布**：全是短句和长短交替可以均值相同，但读感完全不同。
///    节奏是分布，不是均值。
library;

import 'models.dart';
import 'prompt_store.dart';
import 'store_api.dart';

/// 单字动词。tics 判据是「角色名 + 紧跟一个单字动词 + 后面是标点」，
/// 这比滑窗准，也不限名字长度。
const String _verbChars =
    '走站坐躺蹲靠说道问答回笑哭看望盯扫转抬低点摇捏握推拉开'
    '关拿放抓拽扯甩扔砸拍摸擦停顿侧皱咬叹哼耸';

/// 动词后面必须紧跟这些才算句式模板 —— 「林知夏看着」是双字动词，不算。
final RegExp _boundary =
    RegExp(r'[，。！？；：、\s」』”"’）】…—\-]');

final RegExp _sentenceSplit = RegExp(r'[。！？；…]+|\n\s*\n');
final RegExp _dialogStart = RegExp(r'^\s*[“"「『]');

/// 纯功能词。用来判「这四个字里有没有实词」，不是「有没有虚词」。
const Set<String> _functionChars = {
  '的', '了', '是', '在', '我', '他', '她', '它', '们', '这', '那', //
  '有', '没', '就', '都', '很', '也', '再', '要', '不', '或', '者', //
  '着', '些', '一', '个', '和', '与', '对', '把', '被', '从', '到', //
  '为', '以', '之', '其', '所', '而', '及', '等', '得', '地', '过', //
};

class StyleProfile {
  StyleProfile({
    this.name = '',
    this.chars = 0,
    this.sentences = 0,
    this.avgSentence = 0,
    this.stdSentence = 0,
    this.shortRatio = 0,
    this.longRatio = 0,
    this.dialogueRatio = 0,
    this.avgParagraph = 0,
    List<String>? phrases,
    List<String>? tics,
  })  : phrases = phrases ?? <String>[],
        tics = tics ?? <String>[];

  final String name;
  final int chars;
  final int sentences;

  /// 平均句长（字）
  final double avgSentence;

  /// 句长标准差。均值相同、方差不同，读感完全不同 —— 这是节奏。
  final double stdSentence;

  /// 15 字以内 / 40 字以上的句子占比
  final double shortRatio;
  final double longRatio;

  /// 以引号开头的段落占比
  final double dialogueRatio;

  final double avgParagraph;

  /// 作者口癖：高频、不含角色名、实词为主。**要保留**。
  final List<String> phrases;

  /// 句式模板：角色名 + 单字动词，用滥了的惰性写法。**要避开**。
  final List<String> tics;

  bool get isEmpty => sentences < 12;

  /// 给模型的文风锚点。**用数字，不用形容词** ——
  /// 「文笔细腻」对模型没有信息量，「平均句长 18 字、对话占 37%」才有。
  ///
  /// 样本不足 12 句时返回空串：小样本统计出来的数字会误导模型，
  /// 让它为了凑指标把句子写歪，比不给更糟。
  String promptBlock() {
    if (isEmpty) return '';
    final bits = <String>[
      '平均句长 ${avgSentence.toStringAsFixed(0)} 字',
      if (stdSentence >= 6) '句长起伏 ±${stdSentence.toStringAsFixed(0)} 字',
      '短句（15 字内）占 ${(shortRatio * 100).round()}%',
    ];
    if (longRatio > 0.05) {
      bits.add('长句（40 字以上）占 ${(longRatio * 100).round()}%');
    }
    bits.add('对话段占 ${(dialogueRatio * 100).round()}%');
    bits.add('平均段长 ${avgParagraph.toStringAsFixed(0)} 字');

    final ps = PromptStore.instance;
    var line = bits.join('、');
    if (phrases.isNotEmpty) {
      line += ps.fill('frag.style.phrases', {'list': phrases.take(5).join('、')});
    }
    if (tics.isNotEmpty) {
      line += ps.fill('frag.style.tics', {'list': tics.take(6).join('、')});
    }
    return ps.fill('frag.style.anchor', {'line': line});
  }

  Map<String, Object?> toJson() => {
        'name': name,
        'chars': chars,
        'sentences': sentences,
        'avg_sentence': avgSentence,
        'std_sentence': stdSentence,
        'short_ratio': shortRatio,
        'long_ratio': longRatio,
        'dialogue_ratio': dialogueRatio,
        'avg_paragraph': avgParagraph,
        'phrases': phrases,
        'tics': tics,
      };
}

/// 统计一段文本的文风。
///
/// [characterNames] 用来判 tics 和过滤口癖 —— 不传的话 tics 恒为空
/// （这是原版最隐蔽的失效方式：静默返回空表，谁也不知道它没干活）。
StyleProfile analyzeStyle(
  List<String> texts, {
  String name = '',
  List<String> characterNames = const [],
}) {
  final joined = texts.where((t) => t.trim().isNotEmpty).join('\n');
  if (joined.trim().isEmpty) return StyleProfile(name: name);

  // ---- 句子
  final sents = [
    for (final s in joined.split(_sentenceSplit))
      if (s.trim().length >= 2) s.trim()
  ];
  final lens = [for (final s in sents) s.length];
  final avg = lens.isEmpty ? 0.0 : lens.reduce((a, b) => a + b) / lens.length;
  final variance = lens.isEmpty
      ? 0.0
      : lens.map((x) => (x - avg) * (x - avg)).reduce((a, b) => a + b) /
          lens.length;

  // ---- 段落：空行分段（不是单换行）。跟 context.dart 的 paragraphsOf 同口径。
  final paras = [
    for (final p in joined.split(RegExp(r'\n\s*\n')))
      if (p.trim().isNotEmpty) p.trim()
  ];
  final paraLens = [for (final p in paras) p.length];
  final dialog = paras.where((p) => _dialogStart.hasMatch(p)).length;

  final names = [
    for (final n in characterNames)
      if (n.trim().length >= 2) n.trim()
  ];

  // ---- tics：角色名 + 单字动词 + 边界
  final ticCount = <String, int>{};
  for (final n in names) {
    var i = joined.indexOf(n);
    while (i >= 0) {
      final after = i + n.length;
      if (after < joined.length && _verbChars.contains(joined[after])) {
        final b = after + 1;
        if (b >= joined.length || _boundary.hasMatch(joined[b])) {
          final key = '$n${joined[after]}';
          ticCount[key] = (ticCount[key] ?? 0) + 1;
        }
      }
      i = joined.indexOf(n, i + n.length);
    }
  }
  final tics = [
    for (final e in ticCount.entries)
      if (e.value >= 3) e.key
  ]..sort((a, b) => ticCount[b]!.compareTo(ticCount[a]!));

  // ---- 口癖：高频四字短语，实词为主、不含角色名
  final grams = <String, int>{};
  for (final seg in RegExp(r'[\u4e00-\u9fa5]{4,}').allMatches(joined)) {
    final t = seg.group(0)!;
    for (var i = 0; i + 4 <= t.length; i++) {
      final g = t.substring(i, i + 4);
      // 至少 3 个实词：中文短语大多含虚词，按「有一个就丢」会把有用的全滤掉
      if (g.split('').where((c) => !_functionChars.contains(c)).length < 3) {
        continue;
      }
      grams[g] = (grams[g] ?? 0) + 1;
    }
  }
  final ranked = grams.entries.where((e) => e.value >= 4).toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final phrases = <String>[];
  for (final e in ranked) {
    if (names.any((n) => e.key.contains(n))) continue; // 人名不是风格
    if (tics.any((t) => e.key.startsWith(t.substring(0, 2)))) continue;
    phrases.add(e.key);
    if (phrases.length >= 8) break;
  }

  return StyleProfile(
    name: name,
    chars: joined.replaceAll(RegExp(r'\s'), '').length,
    sentences: sents.length,
    avgSentence: avg,
    stdSentence: variance <= 0 ? 0 : _sqrt(variance),
    shortRatio: lens.isEmpty
        ? 0
        : lens.where((x) => x <= 15).length / lens.length,
    longRatio:
        lens.isEmpty ? 0 : lens.where((x) => x >= 40).length / lens.length,
    dialogueRatio: paras.isEmpty ? 0 : dialog / paras.length,
    avgParagraph: paraLens.isEmpty
        ? 0
        : paraLens.reduce((a, b) => a + b) / paraLens.length,
    phrases: phrases,
    tics: tics.take(8).toList(),
  );
}

/// 从一本书最近的若干章统计文风。零依赖，所以自己算平方根。
StyleProfile analyzeBook(StoreApi store, Project book, {int limitChapters = 12}) {
  final chapters = book.ordered();
  final keep = chapters.length <= limitChapters
      ? chapters
      : chapters.sublist(chapters.length - limitChapters);
  final texts = <String>[];
  for (final c in keep) {
    try {
      final t = store.readChapter(book.id, c.id);
      if (t.trim().isNotEmpty) texts.add(t);
    } catch (_) {
      // 单章读失败跳过，不影响整本统计
    }
  }
  return analyzeStyle(
    texts,
    name: book.title,
    characterNames: [for (final c in book.characters) c.name],
  );
}

double _sqrt(double v) {
  if (v <= 0) return 0;
  var x = v;
  for (var i = 0; i < 24; i++) {
    x = (x + v / x) / 2;
  }
  return x;
}
