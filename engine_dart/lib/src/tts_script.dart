/// 把正文拆成「可配音的句子」，并判断每一句是谁说的。
///
/// 这里刻意不做 NLP：中文小说有非常稳定的书面约定 ——
/// 引号里是对白、`名字：` 是对白、括号里是心里话，其余是旁白。
/// 按这套约定切，比丢给模型判断**更稳、更便宜**，而且是可解释的：
/// 用户觉得某句归错了，改角色名就能修正，不用重新训练什么。
///
/// 输出带原文 offset（UTF-16，与 Flutter TextPosition 同一坐标系），
/// 正文那边才能把音频控件钉回它原来的位置。
library;

import 'dart:convert';

import 'sha1.dart';

enum SpeechKind {
  /// 旁白（叙述、动作、环境）。默认由旁白音色读。
  narration,

  /// 角色对白。speaker 是角色名，用于查音色。
  dialogue,

  /// 内心独白（括号里的内容）。默认走旁白音色，但单独标出来，
  /// 方便以后给它配「气声 / 低声」这种独立音色。
  inner,
}

class SpeechSegment {
  const SpeechSegment({
    required this.index,
    required this.kind,
    required this.speaker,
    required this.text,
    required this.start,
    required this.end,
  });

  final int index;
  final SpeechKind kind;

  /// 旁白固定为「旁白」；对白是角色名；识别不出时是「未知」。
  final String speaker;

  /// 送进 TTS 的纯文本（已去掉引号）。
  final String text;

  /// 原文里的起止位置（UTF-16 code unit）。
  final int start;
  final int end;

  int get chars => text.replaceAll(RegExp(r'\s'), '').length;

  /// 内容指纹：文本没改就不用重新合成，也不该再花一次钱。
  String get hash => sha1Hex(utf8.encode(text)).substring(0, 16);

  Map<String, Object?> toJson() => {
        'index': index,
        'kind': kind.name,
        'speaker': speaker,
        'text': text,
        'start': start,
        'end': end,
        'chars': chars,
        'hash': hash,
      };
}

/// 解析整章正文。
///
/// [characters] 是这本书里出现过的角色名与别名 —— 只用来认对白归属，
/// 不参与切句。名字越全，归属越准；给空列表也能跑，只是对白会落到「未知」。
List<SpeechSegment> parseSpeech(
  String text, {
  List<String> characters = const [],
  int maxChars = 120,
}) {
  final names = _cleanNames(characters);
  final out = <SpeechSegment>[];
  var lineStart = 0;
  var lastSpeaker = '';
  var firstLine = true;

  for (final line in text.split('\n')) {
    final lineEnd = lineStart + line.length;
    // 首行如果是「第X章 标题」，不朗读：有声书的章节标题通常单独处理，
    // 混在正文里念一遍会让每章都从一句突兀的标题开始。
    if (firstLine && line.trim().isNotEmpty) {
      firstLine = false;
      if (RegExp(r'^第[0-9一二三四五六七八九十百千零两]+[章节卷回部]').hasMatch(line.trim())) {
        lineStart = lineEnd + 1;
        continue;
      }
    }
    _parseLine(
      line: line,
      base: lineStart,
      names: names,
      lastSpeaker: () => lastSpeaker,
      setLastSpeaker: (v) => lastSpeaker = v,
      out: out,
      maxChars: maxChars,
    );
    lineStart = lineEnd + 1; // +1 是换行符
  }

  // index 最后统一发：中途追加的顺序就是朗读顺序。
  return [
    for (var i = 0; i < out.length; i++)
      SpeechSegment(
        index: i,
        kind: out[i].kind,
        speaker: out[i].speaker,
        text: out[i].text,
        start: out[i].start,
        end: out[i].end,
      ),
  ];
}

/// 只切某一句话（内联音频按段重新合成时用）。
SpeechSegment segmentAt(String text, int start, int end, {int maxChars = 200}) {
  final a = start.clamp(0, text.length);
  final b = end.clamp(a, text.length);
  final raw = a == b ? '' : text.substring(a, b);
  final trimmed = _trim(raw, a);
  return SpeechSegment(
    index: 0,
    kind: SpeechKind.narration,
    speaker: '旁白',
    text: trimmed.$1.length > maxChars
        ? trimmed.$1.substring(0, maxChars)
        : trimmed.$1,
    start: trimmed.$2,
    end: trimmed.$3,
  );
}

void _parseLine({
  required String line,
  required int base,
  required List<String> names,
  required String Function() lastSpeaker,
  required void Function(String) setLastSpeaker,
  required List<SpeechSegment> out,
  required int maxChars,
}) {
  final body = line.trim();
  if (body.isEmpty) return;
  // 纯分隔符 / 纯标点不是句子
  if (RegExp(r'^[\s\-—*=~·。，、；：！？…]+$').hasMatch(body)) return;

  final lead = line.length - line.trimLeft().length;

  // 1) 整行是括号 → 内心独白
  final paren = RegExp(r'^[（(](.+)[）)]$').firstMatch(body);
  if (paren != null) {
    final inner = paren.group(1)!.trim();
    if (inner.isNotEmpty) {
      _emit(out, SpeechKind.inner, '旁白', inner,
          base + lead + 1, base + lead + 1 + inner.length);
    }
    return;
  }

  // 2) `名字：内容` 且名字确实是本书角色 → 整行对白
  final colon = RegExp(r'^([^：:]{1,12})[：:]\s*(.+)$').firstMatch(body);
  if (colon != null) {
    final who = colon.group(1)!.trim();
    if (_matchName(who, names) != null) {
      final said = colon.group(2)!.trim();
      final saidStart = base + lead + body.indexOf(colon.group(2)!) +
          (colon.group(2)!.length - colon.group(2)!.trimLeft().length);
      final clean = _stripQuotes(said);
      if (clean.isNotEmpty) {
        setLastSpeaker(who);
        _emit(out, SpeechKind.dialogue, who, clean, saidStart, saidStart + said.length);
      }
      return;
    }
  }

  // 3) 引号切分：引号外旁白、引号内对白
  final quote = RegExp(r'[「『“"]([^「『”」』"]{1,800})[」』”"]');
  var cursor = 0;
  final matches = quote.allMatches(line).toList();
  if (matches.isEmpty) {
    _emitNarration(out, line.substring(cursor), base, maxChars);
    return;
  }

  for (final m in matches) {
    if (m.start > cursor) {
      _emitNarration(out, line.substring(cursor, m.start), base + cursor, maxChars);
    }
    final said = m.group(1)!.trim();
    if (said.isNotEmpty) {
      final before = line.substring(0, m.start);
      // 中文小说两种写法都常见：
      //   林知夏说：「……」   → 说话人在前
      //   「……」林知夏说。   → 说话人在后
      // 只认前一种，后半本书的对白会全落到「未知」。
      final after = line.substring(
          m.end, (m.end + 24).clamp(m.end, line.length));
      final who = _findSpeaker(before, names, preferFirst: false) ??
          _findSpeaker(after, names, preferFirst: true) ??
          lastSpeaker();
      final label = who.isEmpty ? '未知' : who;
      setLastSpeaker(label);
      final saidStart = base + m.start + 1 +
          (m.group(1)!.length - m.group(1)!.trimLeft().length);
      _emit(out, SpeechKind.dialogue, label, said, saidStart, saidStart + said.length);
    }
    cursor = m.end;
  }
  if (cursor < line.length) {
    _emitNarration(out, line.substring(cursor), base + cursor, maxChars);
  }
}

void _emitNarration(List<SpeechSegment> out, String raw, int base, int maxChars) {
  final trimmed = _trim(raw, base);
  if (trimmed.$1.isEmpty) return;
  final (txt, s, e) = trimmed;
  if (!txt.contains(RegExp(r'[\u4e00-\u9fa5A-Za-z0-9]'))) return;
  for (final piece in _sentences(txt, s, maxChars)) {
    _emit(out, SpeechKind.narration, '旁白', piece.$1, piece.$2, piece.$3);
  }
}

void _emit(List<SpeechSegment> out, SpeechKind kind, String speaker, String text,
    int start, int end) {
  if (text.trim().isEmpty) return;
  out.add(SpeechSegment(
    index: out.length,
    kind: kind,
    speaker: speaker,
    text: text.trim(),
    start: start,
    end: end,
  ));
}

/// 去掉首尾空白，同时把 offset 修正到真正内容上。
(String, int, int) _trim(String raw, int base) {
  final left = raw.length - raw.trimLeft().length;
  final right = raw.trimRight().length;
  if (right <= left) return ('', base, base);
  return (raw.substring(left, right), base + left, base + right);
}

String _stripQuotes(String s) {
  var t = s.trim();
  const pairs = [['「', '」'], ['『', '』'], ['“', '”'], ['"', '"']];
  for (final p in pairs) {
    if (t.startsWith(p[0]) && t.endsWith(p[1]) && t.length >= 2) {
      t = t.substring(1, t.length - 1).trim();
    }
  }
  return t;
}

List<String> _cleanNames(List<String> raw) {
  final seen = <String>{};
  final out = <String>[];
  for (final n in raw) {
    final t = n.trim();
    if (t.length < 2 || t.length > 8) continue;
    if (!seen.add(t)) continue;
    out.add(t);
  }
  // 长名字优先：`林知夏` 与 `知夏` 同时存在时，先匹配长的。
  out.sort((a, b) => b.length.compareTo(a.length));
  return out;
}

/// 从引号前那段文字里找说话人。
///
/// 只看最后 28 个字：中文小说的引导语几乎都贴着引号
/// （`林知夏把杯子放下，低声说：`），再往前翻只会误抓到上一个说话人。
String? _findSpeaker(String around, List<String> names,
    {bool preferFirst = false}) {
  if (names.isEmpty) return null;
  final tail = around.length > 28
      ? (preferFirst ? around.substring(0, 28) : around.substring(around.length - 28))
      : around;
  String? best;
  var bestAt = -1;
  for (final n in names) {
    final i = preferFirst ? tail.indexOf(n) : tail.lastIndexOf(n);
    if (i < 0) continue;
    // 前向：越靠前越可能是刚说话的人；后向：越靠后越贴近引号。
    // 同位置时长的优先（列表已按长度倒序）。
    if (bestAt < 0 || (preferFirst ? i < bestAt : i > bestAt)) {
      bestAt = i;
      best = n;
    }
  }
  return best;
}

String? _matchName(String who, List<String> names) {
  for (final n in names) {
    if (n == who) return n;
  }
  // `林知夏（冷笑）` 这种写法，取括号前的名字
  final head = who.split(RegExp(r'[（(]')).first.trim();
  for (final n in names) {
    if (n == head) return n;
  }
  return null;
}

/// 句子切分：先按句末标点，超长再按逗号，仍超长就硬切。
///
/// 不切太碎是刻意的 —— 一句一请求会把 TTS 的韵律切没，
/// 听感上每个字都在重新起调；120 字左右是实测比较自然的长度。
List<(String, int, int)> _sentences(String text, int base, int maxChars) {
  final out = <(String, int, int)>[];
  var start = 0;
  var i = 0;
  final stops = RegExp(r'[。！？!?…]');

  void push(int a, int b) {
    if (b <= a) return;
    final raw = text.substring(a, b);
    final left = raw.length - raw.trimLeft().length;
    final right = raw.trimRight().length;
    if (right <= left) return;
    out.add((raw.substring(left, right), base + a + left, base + a + right));
  }

  while (i < text.length) {
    final ch = text[i];
    final tooLong = i - start >= maxChars;
    final isStop = stops.hasMatch(ch);
    // 终止符连续（`……」`）要一起吃掉
    if (isStop && !tooLong) {
      var j = i + 1;
      while (j < text.length && (stops.hasMatch(text[j]) || text[j] == '」' ||
          text[j] == '』' || text[j] == '”')) {
        j++;
      }
      push(start, j);
      start = j;
      i = j;
      continue;
    }
    if (tooLong) {
      var cut = -1;
      for (var k = i; k > start; k--) {
        if ('，,；;、'.contains(text[k])) {
          cut = k + 1;
          break;
        }
      }
      final end = cut > start ? cut : i;
      push(start, end);
      start = end;
      i = end;
      continue;
    }
    i++;
  }
  push(start, text.length);
  return out;
}
