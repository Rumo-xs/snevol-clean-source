/// 正文档模型：**Markdown ↔ XML ↔ 纯文本** 三向转换。
///
/// 为什么要有这一层：正文现在存成 `.md` 纯文本，`EditableText` 只吃字符串，
/// 所以加粗、图文环绕都表达不出来。把格式升级成结构化 XML 是必要的第一步，
/// 但**格式不等于能力** —— 编辑器要显示富文本，还需要一个"解析标记 → 生成
/// 可编辑 span"的内核（见 docs/DOC_XML.md 的路线）。
///
/// 这一层的职责就三件事，且互相可验证：
///   1. `mdToXml`：旧书（`.md`）→ 新格式，保证 1153 个章节文件能迁
///   2. `xmlToPlain`：新格式 → 纯文本投影，**TTS / agent / 搜索 / 旧导出全走这条**，
///      换格式不能让这些链路断
///   3. `xmlToMd`：新格式 → Markdown，导出与回退用
///
/// 不引 XML 库：只认自己写出来的那一小撮标签（`doc/p/img/b/i`），
/// 手写解析比引一个通用 DOM 更不容易出错，也和项目里 xml_message.dart 的做法一致。
library;

/// 转义文本里的 XML 实体。
String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

String _unesc(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&amp;', '&');

final RegExp _imgMd = RegExp(r'^!\[([^\]]*)\]\(([^)]+)\)$');
final RegExp _imgXml = RegExp(r'<img ([^>]*)/>');
final RegExp _attr = RegExp(r'(\w+)="([^"]*)"');

/// `标题|w=60|align=center` → (标题, w, align)
(String, String, String) _imgLabel(String raw) {
  final parts = raw.split('|');
  var w = '60';
  var align = 'center';
  for (final p in parts.skip(1)) {
    final i = p.indexOf('=');
    if (i <= 0) continue;
    final k = p.substring(0, i).trim();
    final v = p.substring(i + 1).trim();
    if (k == 'w') w = v;
    if (k == 'align') align = v;
  }
  return (parts.first.trim(), w, align);
}

/// 行内 Markdown → 行内 XML。只做 `**粗**` 与 `*斜*`，别的语法原样保留。
String _inlineToXml(String line) {
  var out = _esc(line);
  // 斜体用 `_x_` 而不是 `*x*`：中文没有空格分词，`李*文`（打码）和 `她说*别动*`
  // 在字符层面长得一样，任何"星号配对"规则都会误伤一边 —— 真实书库体检时
  // 990 章里有 4 章的 `李*文` 被拆成了斜体。下划线在中文正文里几乎不出现，安全。
  // 星号只保留 `**加粗**`（两个连续星号在中文里极少自然出现）。
  out = out.replaceAllMapped(RegExp(r'\*\*(.+?)\*\*'), (m) => '<b>${m[1]}</b>');
  out = out.replaceAllMapped(RegExp(r'(?<!_)_(?!_)(.+?)(?<!_)_(?!_)'),
      (m) => '<i>${m[1]}</i>');
  return out;
}

/// 行内 XML → 行内 Markdown（`xmlToMd` 用）。
String _inlineToMd(String s) {
  var out = s.replaceAllMapped(RegExp(r'<b>(.*?)</b>'), (m) => '**${m[1]}**');
  out = out.replaceAllMapped(RegExp(r'<i>(.*?)</i>'), (m) => '_${m[1]}_');
  return _unesc(out.replaceAll(RegExp(r'<[^>]+>'), ''));
}

/// Markdown 正文 → 文档 XML。
///
/// 段落按空行切；独占一行的 `![...](...)` 变成 `<img/>`；其余行进 `<p>`。
/// 空段落（连续多个空行）不生成空 `<p>` —— 排版由样式负责，不由空段落堆。
String mdToXml(String markdown) {
  final lines = markdown.replaceAll('\r\n', '\n').split('\n');
  final blocks = <String>[];
  var para = <String>[];

  void flush() {
    if (para.isEmpty) return;
    final body = para.map(_inlineToXml).join('\n');
    if (body.trim().isNotEmpty) blocks.add('<p>$body</p>');
    para = <String>[];
  }

  for (final line in lines) {
    final t = line.trim();
    if (t.isEmpty) {
      flush();
      continue;
    }
    final img = _imgMd.firstMatch(t);
    if (img != null) {
      flush();
      final (cap, w, align) = _imgLabel(img[1] ?? '');
      blocks.add('<img src="${_esc(img[2] ?? '')}" w="$w" align="$align"'
          '${cap.isEmpty ? '' : ' caption="${_esc(cap)}"'}/>');
      continue;
    }
    para.add(line);
  }
  flush();

  return '<?xml version="1.0" encoding="UTF-8"?>\n'
      '<doc v="1">\n${blocks.join('\n')}\n</doc>\n';
}

/// 文档 XML → 纯文本投影。
///
/// **这是换格式时最关键的一条**：TTS 分段、agent 读章节、全文搜索、旧导出
/// 全都只认纯文本。投影必须做到"文字一字不差，标记只剩可读的等价物"。
/// 图片投影成 `[插图：标题]` 而不是路径 —— TTS 念路径是噪音。
String xmlToPlain(String xml) {
  final body = _docBody(xml);
  final buf = StringBuffer();
  var lastWasBlock = false;

  for (final m in _blockRe.allMatches(body)) {
    final raw = m.group(0) ?? '';
    if (raw.startsWith('<img')) {
      final attrs = _attrs(raw);
      final cap = attrs['caption'] ?? '';
      if (buf.isNotEmpty && !lastWasBlock) buf.write('\n\n');
      buf.write(cap.isEmpty ? '[插图]' : '[插图：$cap]');
      buf.write('\n\n');
      lastWasBlock = true;
      continue;
    }
    final inner = raw.substring(raw.indexOf('>') + 1, raw.lastIndexOf('</'));
    final text = _unesc(inner.replaceAll(RegExp(r'<[^>]+>'), ''));
    if (text.trim().isEmpty) continue;
    if (buf.isNotEmpty && !lastWasBlock) buf.write('\n\n');
    buf.write(text.trim());
    lastWasBlock = false;
  }
  return buf.toString().trim();
}

/// 文档 XML → Markdown（导出/回退用）。
String xmlToMd(String xml) {
  final body = _docBody(xml);
  final out = <String>[];
  for (final m in _blockRe.allMatches(body)) {
    final raw = m.group(0) ?? '';
    if (raw.startsWith('<img')) {
      final a = _attrs(raw);
      final cap = a['caption'] ?? '';
      final label = '${cap.isEmpty ? '插图' : cap}|w=${a['w'] ?? '60'}'
          '|align=${a['align'] ?? 'center'}';
      out.add('![$label](${a['src'] ?? ''})');
      continue;
    }
    final inner = raw.substring(raw.indexOf('>') + 1, raw.lastIndexOf('</'));
    final text = _inlineToMd(inner);
    if (text.trim().isNotEmpty) out.add(text.trim());
  }
  return out.join('\n\n');
}

final RegExp _blockRe = RegExp(
  r'<img [^>]*/>|<p[^>]*>[\s\S]*?</p>',
  multiLine: true,
);

String _docBody(String xml) {
  final i = xml.indexOf('<doc');
  if (i < 0) return xml;
  final open = xml.indexOf('>', i);
  final close = xml.lastIndexOf('</doc>');
  if (open < 0) return xml;
  return xml.substring(open + 1, close < 0 ? xml.length : close);
}

Map<String, String> _attrs(String tag) {
  final out = <String, String>{};
  for (final m in _attr.allMatches(tag)) {
    out[m[1]!] = _unesc(m[2] ?? '');
  }
  return out;
}

/// 行内片段：一段文字 + 它是不是粗/斜。
///
/// 这就是"文档模型"的最小形态：渲染层（预览、以后的编辑器内核）只认这个，
/// 不需要自己去解 XML。
class DocSpan {
  const DocSpan(this.text, {this.bold = false, this.italic = false});

  final String text;
  final bool bold;
  final bool italic;
}

/// 一个块：段落或图片。
class DocBlock {
  DocBlock.para(this.spans, {this.align = 'left'})
      : isImage = false,
        src = '',
        caption = '',
        width = 60;

  DocBlock.image(this.src, {this.caption = '', this.width = 60, this.align = 'center'})
      : isImage = true,
        spans = const [];

  final bool isImage;
  final List<DocSpan> spans;
  final String src;
  final String caption;
  final int width;
  final String align;

  /// 纯文字（不含格式），搜索与字数用它。
  String get text => spans.map((s) => s.text).join();
}

/// 把文档 XML 解成块序列。只认 [mdToXml] 写出来的标签。
List<DocBlock> parseBlocks(String xml) {
  final body = _docBody(xml);
  final out = <DocBlock>[];
  for (final m in _blockRe.allMatches(body)) {
    final raw = m.group(0) ?? '';
    if (raw.startsWith('<img')) {
      final a = _attrs(raw);
      out.add(DocBlock.image(
        a['src'] ?? '',
        caption: a['caption'] ?? '',
        width: int.tryParse(a['w'] ?? '') ?? 60,
        align: a['align'] ?? 'center',
      ));
      continue;
    }
    final align = _attrs(raw)['align'] ?? 'left';
    final inner = raw.substring(raw.indexOf('>') + 1, raw.lastIndexOf('</'));
    final spans = _parseSpans(inner);
    if (spans.isEmpty) continue;
    out.add(DocBlock.para(spans, align: align));
  }
  return out;
}

/// 行内解析：`<b>` / `<i>` 可以嵌套，纯文本段也要留住。
List<DocSpan> _parseSpans(String inner) {
  final out = <DocSpan>[];
  var i = 0;
  var bold = false;
  var italic = false;
  final re = RegExp(r'</?([bi])>');
  for (final m in re.allMatches(inner)) {
    if (m.start > i) {
      final t = _unesc(inner.substring(i, m.start));
      if (t.isNotEmpty) out.add(DocSpan(t, bold: bold, italic: italic));
    }
    final closing = inner.startsWith('</', m.start);
    if (m[1] == 'b') bold = !closing;
    if (m[1] == 'i') italic = !closing;
    i = m.end;
  }
  if (i < inner.length) {
    final t = _unesc(inner.substring(i));
    if (t.isNotEmpty) out.add(DocSpan(t, bold: bold, italic: italic));
  }
  return out;
}

/// 粗检：这段文本看起来是不是本文档格式（用于决定按哪种方式读）。
bool looksLikeDocXml(String text) {
  final t = text.trimLeft();
  return t.startsWith('<?xml') || t.startsWith('<doc');
}

/// 这是一段图片标记而不是正文（给 TTS 跳过用）。
bool isImageBlock(String line) {
  final t = line.trim();
  return _imgMd.hasMatch(t) || _imgXml.hasMatch(t);
}
