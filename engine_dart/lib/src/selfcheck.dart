/// 三层自检：机器自己判死，人才可能只看一眼。
///
/// 分工写死在这里，别混：
/// 1. **硬判据**（零 token）：字数、段落、专名在场、与上一章接不接得上、伏笔有没有落。
///    这些错了就是错了，不需要模型同意。
/// 2. **结构判据**（零 token）：节奏与复读 —— 抓的是「读起来像机器」的那类问题。
/// 3. **偏好判据**（要调模型）：只判「有没有违反用户立的规矩」，**不打分、不提改进建议**。
///    让它评价「写得好不好」会得到一堆正确的废话，还会盖过前两层。
///
/// 为什么要有这一层：`bin/novel.dart` 写《退潮》时，一次 1688 字被当成成功存下去，
/// 后面每章跟着跑偏。**自主的前提是机器能自检，不是模型更强。**
library;

import 'models.dart';
import 'prompt_store.dart';
import 'prefs_ledger.dart';

class CheckItem {
  CheckItem(this.level, this.code, this.message);

  /// `hard` / `structure`
  final String level;
  final String code;
  final String message;

  Map<String, Object?> toJson() => {
        'level': level,
        'code': code,
        'message': message,
      };
}

class CheckReport {
  CheckReport(this.items);

  final List<CheckItem> items;

  bool get passed => items.isEmpty;

  /// 只把硬判据的失败当成"不能放行"。结构问题记下来给人看，但不拦。
  bool get blocking => items.any((i) => i.level == 'hard');

  List<String> get lines => [for (final i in items) '[${i.level}] ${i.message}'];

  Map<String, Object?> toJson() => {
        'passed': passed,
        'blocking': blocking,
        'items': [for (final i in items) i.toJson()],
      };
}

/// 段落切分：空行分段的 Markdown 正文。
List<String> paragraphsOf(String text) => [
      for (final p in text.split(RegExp(r'\n\s*\n')))
        if (p.trim().isNotEmpty) p.trim()
    ];

int countChars(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').length;

/// 中文 bigram。用来判「和上一章接不接得上」—— 比关键词表稳，也不用维护词表。
Set<String> _bigrams(String text) {
  final t = text.replaceAll(
      RegExp(r'[\s，。！？、；：""''（）《》【】…—·,.!?;:()\[\]"' "'" r']'),
      '');
  final out = <String>{};
  for (var i = 0; i + 1 < t.length; i++) {
    out.add(t.substring(i, i + 2));
  }
  return out;
}

/// 覆盖度：name 的 bigram 有多少比例出现在正文里。
/// 0.5 是拍的：再低会把「签名」这种通用词也放过去，再高则要一字不差。
double _cover(String body, String name) {
  final nb = _bigrams(name);
  if (nb.isEmpty) return 1;
  final bb = _bigrams(body);
  if (bb.isEmpty) return 0;
  final hits = nb.where(bb.contains).length;
  return hits / nb.length;
}

/// 正文里混进说明文字（模型的老毛病：'以下是正文' / '作为AI'）。
const List<String> _metaPhrases = [
  '以下是',
  '作为AI',
  '作为 AI',
  '希望这个',
  '如果需要',
  '（本章完）',
  '字数：',
];

/// 审计一章草稿。纯函数，不碰 IO、不调模型 —— 所以能单测、能预览。
CheckReport auditDraft(
  Project book,
  Chapter chapter,
  String draft, {
  String prevTail = '',
  int minChars = 1800,
  int maxParagraph = 400,
}) {
  final items = <CheckItem>[];
  final chars = countChars(draft);
  final paras = paragraphsOf(draft);
  final body = draft.trim();

  // ---------------- 硬判据
  if (chars < minChars) {
    items.add(CheckItem('hard', 'length', '字数不足：$chars < $minChars'));
  }
  if (paras.length < 5) {
    items.add(CheckItem('hard', 'paragraphs', '段落太少：${paras.length} 段，读起来是整块'));
  }

  final pov = book.characters.where((c) => c.id == chapter.pov).toList();
  if (pov.isNotEmpty && !body.contains(pov.first.name)) {
    items.add(CheckItem('hard', 'pov', '视角角色「${pov.first.name}」没出现'));
  }

  final castNames = <String>[];
  for (final c in book.characters) {
    if (chapter.cast.contains(c.id) || chapter.cast.contains(c.name)) {
      castNames.add(c.name);
    }
  }
  if (castNames.isNotEmpty && !castNames.any(body.contains)) {
    items.add(CheckItem(
        'hard', 'cast', '计划的在场角色一个都没出现：${castNames.join('、')}'));
  }

  // 接不接得上：上一章结尾的 bigram 与本章开头有没有交集。
  // 这是 novel.dart 的坑 —— 模型会把开场重写一遍，上一章她已到镇上，这一章又写"搭车到镇上"。
  if (prevTail.trim().length >= 40) {
    final tail = _bigrams(prevTail.length > 240 ? prevTail.substring(prevTail.length - 240) : prevTail);
    final head = _bigrams(body.length > 400 ? body.substring(0, 400) : body);
    if (tail.isNotEmpty && head.intersection(tail).isEmpty) {
      items.add(CheckItem('hard', 'continuity', '没接上上一章结尾（开头 400 字与上一章末尾无任何重叠）'));
    }
  }

  for (final raw in chapter.debts) {
    // 一章可能挂了多条伏笔，模型常把它们用「；」塞进一条
    for (final part in raw.split(RegExp(r'[；;、,]'))) {
      final name = part.trim();
      if (name.isEmpty) continue;
      // 不能只认字面包含：大纲给的伏笔名是短语（「最后一页签名」），
      // 正文会写成「他翻到最后一页，签名被撕掉了」。改判 bigram 覆盖率。
      //
      // 而且**只记不拦**：伏笔有没有真的埋上，人看一眼就知道；
      // 把它做成硬闸门会因为措辞差异把好稿子判死 —— 误报比漏报贵得多。
      if (!body.contains(name) && _cover(body, name) < 0.6) {
        items.add(CheckItem('structure', 'debt', '计划在本章处理的伏笔「$name」没读到'));
      }
    }
  }

  for (final m in _metaPhrases) {
    if (body.contains(m)) {
      items.add(CheckItem('hard', 'meta', '正文里混进了说明文字「$m」'));
    }
  }

  // ---------------- 结构判据（不拦，只记）
  final avg = paras.isEmpty ? 0 : chars ~/ paras.length;
  if (avg > maxParagraph) {
    items.add(CheckItem('structure', 'pace', '平均段长 $avg 字，偏长'));
  }

  final repeated = _mostRepeated(body);
  if (repeated != null) {
    items.add(CheckItem('structure', 'repeat', '同一句反复出现：$repeated'));
  }

  return CheckReport(items);
}

/// 找出重复 ≥3 次的 12 字片段。复读是长文生成最常见的毛病，而人眼翻 3000 字看不出来。
String? _mostRepeated(String text) {
  const n = 12;
  final t = text.replaceAll(RegExp(r'\s+'), '');
  if (t.length < n * 3) return null;
  final seen = <String, int>{};
  for (var i = 0; i + n <= t.length; i += 6) {
    final k = t.substring(i, i + n);
    seen[k] = (seen[k] ?? 0) + 1;
    if ((seen[k] ?? 0) >= 3) return k;
  }
  return null;
}

/// 偏好判据的提示词。**只问违没违，不问好不好** —— 问"写得好吗"只会得到客套话。
String prefsAuditPrompt(List<Preference> rules, String draft) {
  final list = rules.map((p) => '- ${p.kindLabel}：${p.text}').join('\n');
  return PromptStore.instance
      .fill('usr.check.prefs', {'rules': list, 'draft': draft});
}

/// 解析模型的判定结果。宁可漏报也不误报 —— 误报会让作者去改本来没问题的句子。
List<String> parsePrefsVerdict(String raw) {
  final out = <String>[];
  for (final line in raw.split('\n')) {
    final t = line.trim();
    if (t.isEmpty) continue;
    if (t == '通过' || t.startsWith('通过')) continue;
    if (t.startsWith('违反：') || t.startsWith('违反:')) {
      out.add(t.replaceFirst(RegExp(r'^违反[：:]'), '').trim());
    }
  }
  return out;
}
