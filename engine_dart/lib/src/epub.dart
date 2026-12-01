/// EPUB 3 导出。
///
/// 之前「导出 EPUB」写出来的是 Markdown、只是扩展名叫 .epub —— 阅读器打开是空白。
/// 这里按 EPUB 3.0 的最小合法结构真打一个包：
///
///     mimetype                     ← 必须是第一个条目、不压缩
///     META-INF/container.xml       ← 指向 OPF
///     OEBPS/content.opf            ← 元数据 + manifest + spine
///     OEBPS/nav.xhtml              ← 目录（epub:type="toc"）
///     OEBPS/style.css
///     OEBPS/text/<章节 id>.xhtml   ← 每章一个
///
/// 图片（封面 + 正文插图）会被打进包：书本来就有 `<书>/cover.*` 和
/// `<书>/images/`，导出时视而不见才奇怪。字体与分卷层级仍然不做。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';
import 'paths.dart';
import 'zip.dart';

String _mimeOf(String path) {
  final ext = path.split('.').last.toLowerCase();
  switch (ext) {
    case 'png':
      return 'image/png';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    case 'bmp':
      return 'image/bmp';
    default:
      return 'application/octet-stream';
  }
}

String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

/// 正文里的插图标记：`![标题](images/xxx.png)`。
final RegExp _imgMark = RegExp(r'!\[([^\]]*)\]\(([^)]+)\)');

/// 正文 → xhtml 段落。整行只有一张图时输出 <img>，其余按段落转义。
///
/// [used] 收集真正用到的图片（相对路径 → 绝对路径），最后统一打进 zip；
/// 文件不存在就退回原文，不产生断链。
String _body(String text, Map<String, String> used, String bookDir) {
  final buf = StringBuffer();
  for (final line in const LineSplitter().convert(text)) {
    final t = line.trim();
    if (t.isEmpty) continue;
    final m = _imgMark.firstMatch(t);
    if (m != null && m.group(0) == t) {
      final alt = m.group(1) ?? '';
      final rel = m.group(2)!.trim().replaceAll('\\', '/');
      final abs = joinPath([bookDir, rel]);
      if (bookDir.isNotEmpty && File(abs).existsSync()) {
        used[rel] = abs;
        buf.writeln('    <p class="figure"><img src="../$rel" alt="${_esc(alt)}"/></p>');
        continue;
      }
    }
    buf.writeln('    <p>${_esc(t)}</p>');
  }
  return buf.toString();
}

String _chapterXhtml(Chapter c, String body, Map<String, String> used, String bookDir) {
  final title = _esc(c.display);
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="zh-CN">
<head>
  <meta charset="utf-8"/>
  <title>$title</title>
  <link rel="stylesheet" type="text/css" href="../style.css"/>
</head>
<body>
  <h1>$title</h1>
${_body(body, used, bookDir)}
</body>
</html>
''';
}

const String _container = '''
<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
''';

/// 行高与首行缩进按中文阅读习惯给；不加字体，交给阅读器。
const String _css = '''
body { margin: 1.2em; line-height: 1.85; }
h1 { font-size: 1.35em; margin: 1.2em 0 1em; font-weight: 600; }
p { text-indent: 2em; margin: 0.55em 0; }
p.figure { text-indent: 0; text-align: center; margin: 1.2em 0; }
p.figure img { max-width: 100%; height: auto; }
''';

/// 打一个 EPUB。`contents` 是 章节 id → 正文；
/// [bookDir] 是书目录（用来读封面与插图），空表示不打包图片。
Uint8List buildEpub(Project project, Map<String, String> contents, {String bookDir = ''}) {
  final chapters = project.ordered();
  final title = project.title.isEmpty ? project.id : project.title;

  final items = <ZipEntry>[];
  // 规范硬要求：mimetype 是第一个条目且 stored
  items.add(ZipEntry('mimetype', utf8.encode('application/epub+zip')));
  items.add(ZipEntry('META-INF/container.xml', utf8.encode(_container)));
  items.add(ZipEntry('OEBPS/style.css', utf8.encode(_css)));

  final manifest = StringBuffer()
    ..writeln('    <item id="nav" href="nav.xhtml" '
        'media-type="application/xhtml+xml" properties="nav"/>')
    ..writeln('    <item id="css" href="style.css" media-type="text/css"/>');
  final spine = StringBuffer();
  final toc = StringBuffer();
  final usedImages = <String, String>{};

  for (final c in chapters) {
    final id = 'c_${c.id}';
    manifest.writeln('    <item id="$id" href="text/${c.id}.xhtml" '
        'media-type="application/xhtml+xml"/>');
    spine.writeln('    <itemref idref="$id"/>');
    toc.writeln('      <li><a href="text/${c.id}.xhtml">${_esc(c.display)}</a></li>');
    items.add(ZipEntry('OEBPS/text/${c.id}.xhtml',
        utf8.encode(_chapterXhtml(c, contents[c.id] ?? '', usedImages, bookDir))));
  }

  // 插图：正文里引用到的那几张
  var imgSeq = 0;
  for (final e in usedImages.entries) {
    imgSeq++;
    items.add(ZipEntry('OEBPS/${e.key}', File(e.value).readAsBytesSync()));
    manifest.writeln('    <item id="img$imgSeq" href="${e.key}" '
        'media-type="${_mimeOf(e.key)}"/>');
  }

  // 封面：书目录里的 cover.*，有就带上（EPUB 2 的 meta 与 3 的 properties 都写，
  // 老阅读器才不会把第一页当成封面）
  var coverName = '';
  for (final ext in const ['png', 'jpg', 'jpeg', 'webp']) {
    final f = File(joinPath([bookDir, 'cover.$ext']));
    if (bookDir.isNotEmpty && f.existsSync()) {
      coverName = 'cover.$ext';
      items.add(ZipEntry('OEBPS/images/$coverName', f.readAsBytesSync()));
      manifest.writeln('    <item id="cover-image" href="images/$coverName" '
          'media-type="${_mimeOf(coverName)}" properties="cover-image"/>');
      break;
    }
  }

  // dcterms:modified 必须是 UTC 且精确到秒，否则校验器直接报错
  final now = DateTime.now().toUtc().toIso8601String().split('.').first;

  final opf = '''
<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="bookid">urn:snevol:${_esc(project.id)}</dc:identifier>
    ${coverName.isEmpty ? '' : '<meta name="cover" content="cover-image"/>'}
    <dc:title>${_esc(title)}</dc:title>
    <dc:language>zh-CN</dc:language>
    <meta property="dcterms:modified">${now}Z</meta>
  </metadata>
  <manifest>
$manifest  </manifest>
  <spine>
$spine  </spine>
</package>
''';

  final nav = '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="zh-CN">
<head>
  <meta charset="utf-8"/>
  <title>目录</title>
</head>
<body>
  <nav epub:type="toc" id="toc">
    <h1>目录</h1>
    <ol>
$toc    </ol>
  </nav>
</body>
</html>
''';

  items.add(ZipEntry('OEBPS/content.opf', utf8.encode(opf)));
  items.add(ZipEntry('OEBPS/nav.xhtml', utf8.encode(nav)));

  return writeZip(items);
}
