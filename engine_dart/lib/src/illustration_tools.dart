/// Agent 的正文排版工具：插图管理与文字整理。
///
/// 单独成文件而不是塞进 1400 行的 tools.dart：这两组都是**纯文本变换**
/// （读章节 → 改字符串 → 写回），没有 LLM、没有并发，最该能单独测。
///
/// 插图语法与界面 `InlineImageLayer` 共用一套：
/// `![标题|w=60|align=center](images/x.png)`
library;

import 'book_assets.dart';
import 'models.dart';
import 'store_api.dart';

final RegExp imageMarkRe = RegExp(r'!\[([^\]]*)\]\(([^)]+)\)');

String _s(Map<String, Object?> a, String k) => '${a[k] ?? ''}'.trim();

String _chapter(StoreApi store, Project book, String cid) {
  if (cid.isEmpty) return '';
  return store.readChapter(book.id, cid);
}

void _save(StoreApi store, Project book, String cid, String text) {
  store.writeChapter(book.id, cid, text);
}

/// 解析 `标题|w=60|align=center`。
(String, int, String, String) _label(String raw) {
  final parts = raw.split('|');
  var w = 60;
  var align = 'center';
  for (final p in parts.skip(1)) {
    final i = p.indexOf('=');
    if (i <= 0) continue;
    final k = p.substring(0, i).trim();
    final v = p.substring(i + 1).trim();
    if (k == 'w') w = int.tryParse(v) ?? w;
    if (k == 'align') align = v;
  }
  return (parts.first.trim(), w, align, raw);
}

/// 插图的四种操作：list / insert / layout / remove。
String runIllustrationOps(StoreApi store, Project book, Map<String, Object?> a) {
  final cid = _s(a, 'chapter_id');
  final action = _s(a, 'action');
  if (cid.isEmpty) return '错误：需要 chapter_id';
  final text = _chapter(store, book, cid);
  final marks = imageMarkRe.allMatches(text).toList();

  if (action == 'list') {
    if (marks.isEmpty) return '$cid 里还没有插图';
    final buf = StringBuffer('$cid 共 ${marks.length} 张插图：\n');
    for (var i = 0; i < marks.length; i++) {
      final m = marks[i];
      final (title, w, align, _) = _label(m.group(1) ?? '');
      buf.writeln('${i + 1}. ${title.isEmpty ? "（无标题）" : title} · '
          '${m.group(2)} · $w% $align');
    }
    return buf.toString().trim();
  }

  if (action == 'insert') {
    final id = _s(a, 'image_id');
    final rows = BookAssets(store).images(book.id);
    final hit = rows.where((r) => '${r['id']}' == id).toList();
    if (id.isEmpty || hit.isEmpty) {
      final known = rows.map((r) => '${r['id']}(${r['title']})').take(8).join('、');
      return '错误：图片库里没有 image_id=$id。可用：${known.isEmpty ? "（库是空的）" : known}';
    }
    final w = (int.tryParse(_s(a, 'width')) ?? 60).clamp(20, 100);
    final align = ['left', 'center', 'right'].contains(_s(a, 'align'))
        ? _s(a, 'align')
        : 'center';
    final title = _s(a, 'title');
    final mark = '![$title|w=$w|align=$align](images/${hit.first['file']})';

    final anchor = _s(a, 'anchor');
    var at = text.length;
    if (anchor.isNotEmpty) {
      final i = text.indexOf(anchor);
      if (i < 0) return '错误：正文里找不到 anchor「$anchor」，请逐字抄原文片段';
      var end = text.indexOf('\n', i + anchor.length);
      if (end < 0) end = text.length;
      at = end;
    }
    final next = '${text.substring(0, at)}\n\n$mark${text.substring(at)}';
    _save(store, book, cid, next);
    return '已插入插图 ${hit.first['file']}（$w% $align）到 $cid 的'
        '${anchor.isEmpty ? "章末" : "「$anchor」之后"}。\n'
        '标记：$mark';
  }

  final index = int.tryParse(_s(a, 'index')) ?? 0;
  if (action != 'layout' && action != 'remove') {
    return '错误：action 只能是 list / insert / layout / remove';
  }
  if (index < 1 || index > marks.length) {
    return '错误：index 要在 1..${marks.length} 之间（这章有 ${marks.length} 张插图）';
  }
  final m = marks[index - 1];

  if (action == 'remove') {
    _save(store, book, cid, text.replaceRange(m.start, m.end, ''));
    return '已移除 $cid 的第 $index 张插图（图片文件仍在图片库里）';
  }

  final (title, w0, a0, _) = _label(m.group(1) ?? '');
  final w = (int.tryParse(_s(a, 'width')) ?? w0).clamp(20, 100);
  final align = ['left', 'center', 'right'].contains(_s(a, 'align')) ? _s(a, 'align') : a0;
  final label = '$title|w=$w|align=$align';
  final raw = text.substring(m.start, m.end);
  final old = m.group(1) ?? '';
  final rebuilt = raw.replaceRange(m.start + 2 - m.start, m.start + 2 - m.start + old.length,
      label);
  _save(store, book, cid, text.replaceRange(m.start, m.end, rebuilt));
  return '已把 $cid 第 $index 张插图改成 $w% $align。\n标记：$rebuilt';
}

/// 正文整理：stats / tight / indent / dedent。
///
/// 纯文本内核能做的"Word 常用操作"就这些；加粗、字体、图文环绕需要换富文本
/// 内核（见 docs/RICH_TEXT_ROADMAP.md），别在这里假装做得到。
String runTextOps(StoreApi store, Project book, Map<String, Object?> a) {
  final cid = _s(a, 'chapter_id');
  final action = _s(a, 'action');
  if (cid.isEmpty) return '错误：需要 chapter_id';
  final text = _chapter(store, book, cid);

  if (action == 'stats') {
    final chars = text.replaceAll(RegExp(r'\s'), '').length;
    final paras = text.split(RegExp(r'\n\s*\n')).where((p) => p.trim().isNotEmpty).length;
    final pics = imageMarkRe.allMatches(text).length;
    return '$cid：正文 $chars 字 / $paras 段 / $pics 张插图 / 共 ${text.length} 字符';
  }

  if (action == 'tight') {
    final next = text.replaceAll(RegExp(r'\n{3,}'), '\n\n').trimRight() + '\n';
    _save(store, book, cid, next);
    return '已收紧 $cid 的多余空行（连续空行压成一个），正文内容没改';
  }

  if (action == 'indent' || action == 'dedent') {
    final lines = text.split('\n');
    final out = <String>[];
    for (final line in lines) {
      if (line.isEmpty || imageMarkRe.hasMatch(line)) {
        out.add(line);
        continue;
      }
      if (action == 'dedent') {
        out.add(line.startsWith('　　') ? line.substring(2) : line);
      } else {
        out.add(line.startsWith('　　') ? line : '　　$line');
      }
    }
    _save(store, book, cid, out.join('\n'));
    return '已${action == 'indent' ? "加" : "去"} $cid 每段首行缩进（两个全角空格）';
  }

  return '错误：action 只能是 stats / tight / indent / dedent';
}
