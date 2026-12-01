/// 电子书导入：txt / md / epub / docx → 章节列表。
///
/// 单独一个文件，因为这里要处理三件杂事：编码回落、zip 解包、HTML 去标签。
/// 塞进 `routes_extra` 会让那个本来就长的文件更难读。
///
/// **接口形状照 Python 版 `writing/import_book.py`**：收的是**文件路径**，
/// 不是正文。之前这里收 `text`、返回 `{chapters:[{title,words}], total}`，
/// 跟前端要的 `{count,total_chars,encoding,chapters:[{title,first_line,chars}]}`
/// 一个字段都对不上 —— 表现就是「三种格式导入全部异常」。
library;

import 'dart:convert';
import 'dart:io';

import 'textio.dart';
import 'zip.dart';

class ImportedChapter {
  ImportedChapter(this.title, this.body);

  final String title;
  final String body;
}

class ImportResult {
  ImportResult({
    required this.file,
    required this.format,
    required this.encoding,
    required this.chapters,
  });

  final String file;
  final String format;
  final String encoding;
  final List<ImportedChapter> chapters;

  int get totalChars => chapters.fold(0, (n, c) => n + c.body.length);
}

const List<String> importFormats = ['txt', 'md', 'epub', 'docx'];

/// 按扩展名分派。txt / md 直接读，epub / docx 都是 zip，解包后取正文。
ImportResult importEbook(String pathStr) {
  final f = File(pathStr);
  if (!f.existsSync()) throw StateError('文件不存在：$pathStr');
  final ext = _ext(pathStr);
  switch (ext) {
    case 'epub':
      return _epub(f);
    case 'docx':
      return _docx(f);
    case 'txt':
    case 'md':
    case 'text':
      return _plain(f);
    default:
      throw StateError('不支持的格式 .$ext（支持 ${importFormats.join(' / ')}）');
  }
}

// ---------------------------------------------------------------- 纯文本

ImportResult _plain(File f) {
  final got = decodeBytes(f.readAsBytesSync());
  final chapters = splitChapters(got.text);
  if (chapters.isEmpty) throw StateError('解析后没有正文');
  return ImportResult(
    file: _name(f.path),
    format: _ext(f.path),
    encoding: got.encoding,
    chapters: [for (final c in chapters) ImportedChapter(c.$1, c.$2)],
  );
}

// ---------------------------------------------------------------- epub

ImportResult _epub(File f) {
  final files = unzip(f.readAsBytesSync());
  final container = files['META-INF/container.xml'];
  if (container == null) throw StateError('EPUB 缺少 META-INF/container.xml');

  final opfPath = RegExp(r'full-path="([^"]+)"')
      .firstMatch(utf8.decode(container, allowMalformed: true))
      ?.group(1);
  if (opfPath == null) throw StateError('EPUB 的 container.xml 里找不到 rootfile');

  final opfBytes = files[_resolve('', opfPath)];
  if (opfBytes == null) throw StateError('EPUB 缺少 $opfPath');
  final opf = utf8.decode(opfBytes, allowMalformed: true);
  final base = opfPath.contains('/')
      ? '${opfPath.substring(0, opfPath.lastIndexOf('/'))}/'
      : '';

  // id → href。属性顺序不固定，两种写法都要认（Python 版也是这么干的）。
  final idHref = <String, String>{};
  for (final m in RegExp(r'<item\b[^>]*>').allMatches(opf)) {
    final tag = m.group(0)!;
    final id = RegExp(r'\bid="([^"]+)"').firstMatch(tag)?.group(1);
    final href = RegExp(r'\bhref="([^"]+)"').firstMatch(tag)?.group(1);
    if (id != null && href != null) idHref[id] = href;
  }
  final spine = [
    for (final m in RegExp(r'<itemref\b[^>]*idref="([^"]+)"').allMatches(opf))
      m.group(1)!
  ];

  final chapters = <ImportedChapter>[];
  for (final idref in spine) {
    final href = idHref[idref];
    if (href == null) continue;
    final data = files[_resolve(base, href)];
    if (data == null) continue;
    final body = _htmlToText(utf8.decode(data, allowMalformed: true));
    if (body.length < 200) continue; // 封面页 / 目录页不算正文
    final first = body.split('\n').first.trim();
    final title = first.isEmpty
        ? '未命名'
        : (first.length > 40 ? first.substring(0, 40) : first);
    chapters.add(ImportedChapter(title, body));
  }
  if (chapters.isEmpty) throw StateError('EPUB 里没有找到可用的正文');
  return ImportResult(
      file: _name(f.path), format: 'epub', encoding: 'utf-8', chapters: chapters);
}

// ---------------------------------------------------------------- docx

ImportResult _docx(File f) {
  final files = unzip(f.readAsBytesSync());
  final doc = files['word/document.xml'];
  if (doc == null) throw StateError('DOCX 缺少 word/document.xml');
  final xml = utf8.decode(doc, allowMalformed: true);

  // 段落 → 一行；只取 <w:t> 里的文字（其余是排版指令）
  final buf = StringBuffer();
  for (final m in RegExp(r'<w:p\b[^>]*>([\s\S]*?)</w:p>').allMatches(xml)) {
    final inner = m.group(1) ?? '';
    final text = RegExp(r'<w:t\b[^>]*>([\s\S]*?)</w:t>')
        .allMatches(inner)
        .map((x) => x.group(1) ?? '')
        .join();
    buf.writeln(_unescape(text));
  }
  final body = buf.toString().trim();
  if (body.isEmpty) throw StateError('DOCX 里没有文字（可能是扫描件转的图）');

  final chapters = splitChapters(body);
  if (chapters.isEmpty) throw StateError('解析后没有正文');
  return ImportResult(
    file: _name(f.path),
    format: 'docx',
    encoding: 'utf-8',
    chapters: [for (final c in chapters) ImportedChapter(c.$1, c.$2)],
  );
}

// ---------------------------------------------------------------- 拆章

/// 按「第 X 章 / 第 X 回」切分导入文本。
///
/// 与 Python 版对齐的两处行为：
/// - 第一个标题之前的内容够长（≥200 字）就当「序章」，否则丢掉（通常是书名页）；
/// - 正文不足 20 字的章节跳过（多半是目录项）。
List<(String, String)> splitChapters(String text) {
  final re = RegExp(r'^\s*(第\s*[0-9一二三四五六七八九十百千]+\s*[章回节].*)$',
      multiLine: true);
  final matches = re.allMatches(text).toList();
  if (matches.isEmpty) {
    // 整篇没有章节标题：短的当一章；长的按段落切成约 3000 字一章。
    // 不然一本 3 万字的小说会变成「1 章 38833 字」——正文根本没法写，
    // 光是上下文装配就会把窗口撑爆。
    return _splitBySize(text.trim());
  }

  final out = <(String, String)>[];
  final head = text.substring(0, matches[0].start).trim();
  if (head.length >= 200) out.add(('序章', head));

  for (var i = 0; i < matches.length; i++) {
    final m = matches[i];
    final end = i + 1 < matches.length ? matches[i + 1].start : text.length;
    // 从标题末尾开始切，不用 replaceFirst —— 标题文字在正文里也会出现，替换会切错
    final body = text.substring(m.end, end).trim();
    if (body.length < 20) continue;
    out.add((m.group(1)!.trim(), body));
  }
  // 有标题但没一章够长（极短的样章），退回整篇当一章，别让人白选文件
  if (out.isEmpty) return [('第一段', text.trim())];
  return out;
}

// ---------------------------------------------------------------- 内部

/// 没有章节标题的长文本：按段落贪心切分，每章约 [target] 字。
/// 少于两章的量（<= 2×target）不切 —— 硬切只会把一篇完整的短文拆散。
List<(String, String)> _splitBySize(String text, {int target = 3000}) {
  if (text.length <= target * 2) {
    return text.isEmpty ? const [] : [('第一段', text)];
  }
  final paras = [
    for (final p in text.split(RegExp(r'\n\s*\n')))
      if (p.trim().isNotEmpty) p.trim()
  ];
  final out = <(String, String)>[];
  final buf = StringBuffer();
  var n = 1;

  void flush() {
    final body = buf.toString().trim();
    if (body.isEmpty) return;
    out.add(('第 $n 部分', body));
    n++;
    buf.clear();
  }

  for (final p in paras) {
    buf.writeln(p);
    buf.writeln();
    if (buf.length >= target) flush();
  }
  flush();
  return out.isEmpty ? [('第一段', text)] : out;
}

String _ext(String path) {
  final i = path.lastIndexOf('.');
  if (i < 0 || i == path.length - 1) return '';
  return path.substring(i + 1).toLowerCase();
}

String _name(String path) => path.replaceAll('\\', '/').split('/').last;

/// 相对路径解析（epub 里的 href 可能是 `../Text/ch1.xhtml`）。
String _resolve(String base, String href) {
  final parts = <String>[];
  for (final seg in '$base$href'.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (parts.isNotEmpty) parts.removeLast();
      continue;
    }
    parts.add(seg);
  }
  return parts.join('/');
}

/// xhtml → 纯文本：块级标签转换行，其余标签剥掉，实体还原。
String _htmlToText(String html) {
  var s = html.replaceAll(
      RegExp(r'<(script|style)\b[^>]*>[\s\S]*?</\1>', caseSensitive: false), '');
  s = s.replaceAll(
      RegExp(r'</?(p|div|br|h[1-6]|li|tr|section|article)\b[^>]*>',
          caseSensitive: false),
      '\n');
  s = s.replaceAll(RegExp(r'<[^>]+>'), '');
  s = _unescape(s).replaceAll('\r\n', '\n');
  final lines = <String>[];
  for (final ln in s.split('\n')) {
    final t = ln.replaceAll(RegExp(r'[ \t\u3000]+'), ' ').trim();
    if (t.isNotEmpty) lines.add(t);
  }
  return lines.join('\n');
}

/// `&amp;` 必须最后换，否则 `&amp;lt;` 会被还原成 `<`。
String _unescape(String s) {
  var t = s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'");
  t = t.replaceAllMapped(RegExp(r'&#(\d+);'),
      (m) => String.fromCharCode(int.parse(m.group(1)!)));
  t = t.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'),
      (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)));
  return t.replaceAll('&amp;', '&');
}
