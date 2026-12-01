// 电子书导入自检：`dart run bin/importtest.dart`
//
// 起因：三种格式全部导不进来。根因是 Dart 引擎的接口收的是 `text`，
// 而前端传的是 `path`，返回字段名还是另一套（`total` vs `count`）。
// 这个文件钉住三件事：**接路径、四种格式能解析、返回形状对得上前端**。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

// ---- 最小 zip 构造（stored 模式，引擎不校验 CRC，填 0 即可）
Uint8List _le16(int v) => Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);
Uint8List _le32(int v) => Uint8List.fromList(
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);

Uint8List buildZip(Map<String, List<int>> files) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  var offset = 0;
  for (final e in files.entries) {
    final name = utf8.encode(e.key);
    final data = e.value;
    final local = BytesBuilder();
    local.add([0x50, 0x4b, 0x03, 0x04]);
    local.add(_le16(20));
    local.add(_le16(0));
    local.add(_le16(0)); // stored
    local.add(_le16(0));
    local.add(_le16(0));
    local.add(_le32(0)); // crc
    local.add(_le32(data.length));
    local.add(_le32(data.length));
    local.add(_le16(name.length));
    local.add(_le16(0));
    local.add(name);
    local.add(data);
    final bytes = local.toBytes();

    central.add([0x50, 0x4b, 0x01, 0x02]);
    central.add(_le16(20));
    central.add(_le16(20));
    central.add(_le16(0));
    central.add(_le16(0));
    central.add(_le16(0));
    central.add(_le16(0));
    central.add(_le32(0));
    central.add(_le32(data.length));
    central.add(_le32(data.length));
    central.add(_le16(name.length));
    central.add(_le16(0));
    central.add(_le16(0));
    central.add(_le16(0));
    central.add(_le16(0));
    central.add(_le32(0));
    central.add(_le32(offset));
    central.add(name);

    out.add(bytes);
    offset += bytes.length;
  }
  final cd = central.toBytes();
  final eocd = BytesBuilder();
  eocd.add([0x50, 0x4b, 0x05, 0x06]);
  eocd.add(_le16(0));
  eocd.add(_le16(0));
  eocd.add(_le16(files.length));
  eocd.add(_le16(files.length));
  eocd.add(_le32(cd.length));
  eocd.add(_le32(offset));
  eocd.add(_le16(0));
  out.add(cd);
  out.add(eocd.toBytes());
  return out.toBytes();
}

/// 一句 19 字，×12 ≈ 228 字。epub 的正文门槛是 200，留够余量。
String body(int n) => '他把门推开，雨声灌进来，地上湿了一片。' * 12;

void main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-import-');
  final dir = tmp.path.replaceAll('\\', '/');

  try {
    // ---------------- txt：序章 + 三章
    final txt = File('$dir/门后.txt')
      ..writeAsStringSync('书名页上的字\n\n${'序' * 250}\n\n'
          '第一章 归来\n\n${body(1)}\n\n'
          '第二章 雪\n\n${body(2)}\n\n'
          '第三章 灯\n\n${body(3)}\n');
    final r = importEbook(txt.path);
    eq('txt 识别出序章 + 三章', r.chapters.length, 4);
    eq('txt 第一章标题', r.chapters[1].title, '第一章 归来');
    eq('txt 编码', r.encoding, 'utf-8');
    check('txt 总字数算得出', r.totalChars > 600, '${r.totalChars}');
    check('序章被认出来', r.chapters.first.title == '序章', r.chapters.first.title);
    check('标题不在正文里重复',
        !r.chapters[1].body.startsWith('第一章'), r.chapters[1].body.substring(0, 12));

    // ---------------- md 走同一条路
    final md = File('$dir/笔记.md')
      ..writeAsStringSync('第一章 起\n\n${body(1)}\n\n第二章 落\n\n${body(2)}\n');
    eq('md 也能拆章', importEbook(md.path).chapters.length, 2);

    // ---------------- 没有章节标题：短的一章，长的自动切
    final flat = File('$dir/散文.txt')..writeAsStringSync('没有标题的一段文字。' * 30);
    final fr = importEbook(flat.path);
    eq('无标题的短文整篇算一章', fr.chapters.length, 1);
    eq('无标题时的默认标题', fr.chapters.first.title, '第一段');

    // 3 万字塞成一章没法用：上下文装不进，写作工具也没法定位
    final longText = [
      for (var i = 0; i < 150; i++)
        '这是第$i个自然段，讲述一些并不重要的事情，只是为了把字数堆上去，'
            '好在分段的时候有足够的料可以切，不至于切出空章来。'
    ].join('\n\n');
    final long = File('$dir/长篇.txt')..writeAsStringSync(longText);
    final lr = importEbook(long.path);
    check('无标题的长文本自动分章', lr.chapters.length > 1,
        '${lr.chapters.length} 章 / ${lr.totalChars} 字');
    check('切完没有空章', lr.chapters.every((c) => c.body.length >= 500),
        lr.chapters.map((c) => c.body.length).join(','));
    final rawChars = longText.replaceAll(RegExp(r'\s'), '').length;
    check('切完正文没丢字', (lr.totalChars - rawChars).abs() < rawChars * 0.05,
        '${lr.totalChars} vs $rawChars');

    // ---------------- epub
    final epub = File('$dir/测试书.epub')
      ..writeAsBytesSync(buildZip({
        'META-INF/container.xml': utf8.encode(
            '<?xml version="1.0"?><container><rootfiles>'
            '<rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>'
            '</rootfiles></container>'),
        'OEBPS/content.opf': utf8.encode(
            '<?xml version="1.0"?><package><manifest>'
            '<item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>'
            '<item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>'
            '</manifest><spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>'),
        'OEBPS/ch1.xhtml': utf8.encode(
            '<html><body><h2>第一章 海</h2><p>${body(1)}</p></body></html>'),
        'OEBPS/ch2.xhtml': utf8.encode(
            '<html><body><h2>第二章 岸</h2><p>${body(2)}</p></body></html>'),
      }));
    final er = importEbook(epub.path);
    eq('epub 两章', er.chapters.length, 2);
    eq('epub 第一章标题', er.chapters.first.title, '第一章 海');
    check('epub 去掉了标签', !er.chapters.first.body.contains('<p>'),
        er.chapters.first.body.substring(0, 20));
    check('epub 正文够长', er.chapters.first.body.length > 200);

    // ---------------- docx
    final docx = File('$dir/稿子.docx')
      ..writeAsBytesSync(buildZip({
        'word/document.xml': utf8.encode(
            '<?xml version="1.0"?><w:document><w:body>'
            '<w:p><w:r><w:t>第一章 归</w:t></w:r></w:p>'
            '<w:p><w:r><w:t>${body(1)}</w:t></w:r></w:p>'
            '<w:p><w:r><w:t>第二章 去</w:t></w:r></w:p>'
            '<w:p><w:r><w:t>${body(2)}</w:t></w:r></w:p>'
            '</w:body></w:document>'),
      }));
    final dr = importEbook(docx.path);
    eq('docx 两章', dr.chapters.length, 2);
    check('docx 取到了 <w:t> 的文字', dr.chapters.first.body.contains('雨声'),
        dr.chapters.first.body.substring(0, 20));

    // ---------------- 错误要说人话
    var threw = '';
    try {
      importEbook('$dir/不存在.txt');
    } catch (e) {
      threw = '$e';
    }
    check('文件不存在有明确报错', threw.contains('文件不存在'), threw);

    final bad = File('$dir/封面.jpg')..writeAsStringSync('x');
    threw = '';
    try {
      importEbook(bad.path);
    } catch (e) {
      threw = '$e';
    }
    check('不支持的格式说清楚支持哪些',
        threw.contains('不支持的格式') && threw.contains('epub'), threw);

    // ---------------- 路由：前端要的字段一个都不能少
    final store = ProjectStoreV2('$dir/books');
    final server = EngineServer(
      token: '',
      store: store,
      registry: Registry(dirs: const [], keyDir: '', env: const <String, String>{}),
    );
    final local = LocalEngine(server);

    final pv = await local.call('POST', '/v1/import/preview',
        body: {'path': txt.path}) as Map;
    eq('preview 有 count', (pv['count'] as num?)?.toInt(), 4);
    check('preview 有 total_chars', ((pv['total_chars'] as num?) ?? 0) > 600, '$pv');
    eq('preview 有 encoding', pv['encoding'], 'utf-8');
    eq('preview 有 format', pv['format'], 'txt');
    final firstRow = ((pv['chapters'] as List).first as Map);
    check('每行有 first_line', '${firstRow['first_line']}'.isNotEmpty, '$firstRow');
    check('每行有 chars', ((firstRow['chars'] as num?) ?? 0) > 0, '$firstRow');
    check('每行有 title', '${firstRow['title']}'.isNotEmpty, '$firstRow');

    final cm = await local.call('POST', '/v1/import/commit',
        body: {'path': txt.path, 'title': ''}) as Map;
    final pid = ((cm['project'] as Map)['id']).toString();
    eq('commit 建成 4 章', (cm['chapters'] as num?)?.toInt(), 4);
    // 界面读的是 `got['project_id'] as String` —— 少这一项就是空指针（真踩过）
    eq('commit 回了 project_id', '${cm['project_id']}', pid);
    eq('commit 回了 title', cm['title'], '门后');
    final book = store.get(pid)!;
    eq('书里真的有 4 章', book.chapters.length, 4);
    // 第一是「序章」（全是「序」字），正文在后面的章节里
    check(
        '正文落盘了',
        book.chapters.any(
            (c) => store.readChapter(pid, c.id).contains('他把门推开')));

    // 路径为空要报清楚，而不是 500
    var code = 0;
    var msg = '';
    try {
      await local.call('POST', '/v1/import/preview', body: {'path': ''});
    } on LocalError catch (e) {
      code = e.status;
      msg = e.message;
    }
    eq('空路径回 400', code, 400);
    check('空路径的提示是人话', msg.contains('文件路径'), msg);
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  if (_fails.isEmpty) {
    stdout.writeln('电子书导入 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
