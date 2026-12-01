import 'package:flutter/material.dart';

import '../core/theme.dart';
import 'mermaid_chart.dart';

/// 会话里的 Markdown 渲染。
///
/// 为什么不引第三方包：`flutter_markdown` 自带一套 Material 主题（代码块底色、
/// 链接色、列表缩进），要压成水墨风得逐条覆盖；而 Agent 的回答实际只用得到
/// 标题、列表、粗体、行内代码、引用这几种。自己解析反而是最短的路。
///
/// 支持：
///   · 块级：`#`~`######` 标题、`- /*/+` 无序列表、`1.` 有序列表、
///     `> ` 引用、``` 围栏代码、`---` 分隔线、空行分段
///   · 行内：`**粗**`、`*斜*`、`` `代码` ``、`~~删除~~`、`[文字](链接)`（只取文字）
class MdText extends StatelessWidget {
  const MdText(this.text, {super.key, this.style, this.maxWidth, this.onLink});

  final String text;
  final TextStyle? style;

  /// 点软链接 `[[k004]]` / `[[ch012@原文]]` 时回调。为空则退化成普通文字。
  final void Function(String target)? onLink;

  /// 列表等块需要知道可用宽度，默认交给父级
  final double? maxWidth;

  static TextStyle get _base => serif(13.5, height: 1.72);

  @override
  Widget build(BuildContext context) {
    final base = (style ?? _base);
    final blocks = parseMarkdownBlocks(text);
    if (blocks.isEmpty) return const SizedBox.shrink();

    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < blocks.length; i++) ...[
          if (i > 0) SizedBox(height: blocks[i].gapBefore),
          _blockWidget(blocks[i], base),
        ],
      ],
    );

    // SelectionArea 让整段可跨块选中复制，比一堆各自的 SelectableText 好用
    return SelectionArea(child: column);
  }

  /// 表格。列宽按各列最长内容分配 —— 章号那列只要几十像素，
  /// 梗概那列要占大半屏；等宽会把长文本挤成一列竖排的字。
  Widget _table(MdBlock b, TextStyle base) {
    final rows = b.rows;
    if (rows.isEmpty) return const SizedBox.shrink();
    final cols = rows.first.length;
    if (cols == 0) return const SizedBox.shrink();

    // **按显示宽度算，不是按字符数**：一个汉字排版上占两个英文字符的宽，
    // 用 runes.length 会让中文列只分到一半宽度 → 文字被压成竖排、再溢出
    // （界面上那串「OVERFLOWED BY 38 PIXELS」就是这么来的）。
    final weights = List<int>.generate(cols, (c) {
      var longest = 2;
      for (final r in rows) {
        final n = _displayWidth(c < r.length ? r[c] : '');
        if (n > longest) longest = n;
      }
      return longest.clamp(2, 56);
    });

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        border: Border.all(color: T.inkLineFaint),
        borderRadius: BorderRadius.circular(4),
      ),
      clipBehavior: Clip.antiAlias,
      child: Table(
        columnWidths: {
          for (var i = 0; i < cols; i++) i: FlexColumnWidth(weights[i].toDouble()),
        },
        border: TableBorder(
          horizontalInside: const BorderSide(color: T.inkLineFaint),
          verticalInside: const BorderSide(color: T.inkLineFaint, width: 0.6),
        ),
        defaultVerticalAlignment: TableCellVerticalAlignment.top,
        children: [
          for (var r = 0; r < rows.length; r++)
            TableRow(
              decoration: r == 0
                  ? const BoxDecoration(color: Color(0x0A2A2723))
                  : null,
              children: [
                for (var c = 0; c < cols; c++)
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                    child: Text.rich(
                      TextSpan(
                        // **表格里不渲染软链接 chip**。
                        // `[[k004]]` 会变成固定宽度的 WidgetSpan，而 WidgetSpan
                        // 不参与 Table 的列宽分配 —— 它直接把单元格撑破，
                        // 文字被压成竖排、后面跟着 "OVERFLOWED BY 127 PIXELS"。
                        // 表格里退化成纯文本（不可点，但排得下）。
                        children: inlineSpans(
                          c < rows[r].length ? rows[r][c] : '',
                          base,
                          color: r == 0 ? T.text : T.textDim,
                          onLink: null,
                        ),
                      ),
                      style: base.copyWith(
                        fontSize: base.fontSize! - 1,
                        height: 1.5,
                        fontWeight: r == 0 ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  /// 排版宽度：CJK 算 2，其余算 1。
  static int _displayWidth(String s) {
    var w = 0;
    for (final r in s.runes) {
      final cjk = (r >= 0x2E80 && r <= 0xA4CF) ||
          (r >= 0xAC00 && r <= 0xD7A3) ||
          (r >= 0xF900 && r <= 0xFAFF) ||
          (r >= 0xFE30 && r <= 0xFE6F) ||
          (r >= 0xFF00 && r <= 0xFF60) ||
          (r >= 0x20000 && r <= 0x3FFFD);
      w += cjk ? 2 : 1;
    }
    return w;
  }

  Widget _blockWidget(MdBlock b, TextStyle base) {
    switch (b.kind) {
      case MdBlockKind.heading:
        // 标题：只加粗加高，不引第二种字体 —— 会话气泡里字号跳太狠会散
        final size = switch (b.level) {
          1 => 16.0,
          2 => 14.8,
          3 => 14.0,
          _ => 13.5,
        };
        return Text.rich(
          TextSpan(children: inlineSpans(b.text, base, baseSize: size, onLink: onLink)),
          style: base.copyWith(
            fontSize: size,
            height: 1.55,
            fontWeight: FontWeight.w700,
            color: T.text,
          ),
        );

      case MdBlockKind.bullet:
      case MdBlockKind.ordered:
        final marker = b.kind == MdBlockKind.bullet ? b.marker : '${b.index}.';
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: b.kind == MdBlockKind.bullet ? 12 : 20,
              child: Text(
                marker,
                style: base.copyWith(
                  color: T.textFaint,
                  fontWeight: FontWeight.w600,
                  height: 1.85,
                ),
              ),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text.rich(
                TextSpan(children: inlineSpans(b.text, base, onLink: onLink)),
                style: base.copyWith(height: 1.68),
              ),
            ),
          ],
        );

      case MdBlockKind.quote:
        return Container(
          padding: const EdgeInsets.only(left: 9),
          decoration: const BoxDecoration(
            border: Border(left: BorderSide(color: T.inkLine, width: 2)),
          ),
          child: Text.rich(
            TextSpan(
              children: inlineSpans(b.text, base, color: T.textDim, onLink: onLink),
            ),
            style: base.copyWith(color: T.textDim),
          ),
        );

      case MdBlockKind.code:
        if (b.lang == 'mermaid') {
          return MermaidChart(b.text, height: 280);
        }
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
          decoration: BoxDecoration(
            color: const Color(0x0F2A2723),
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            b.text,
            style: base.copyWith(
              fontFamily: 'Consolas',
              fontFamilyFallback: const ['Courier New', 'monospace'],
              fontSize: 12,
              height: 1.55,
            ),
          ),
        );

      case MdBlockKind.hr:
        return Container(height: 1, color: T.inkLineFaint);

      case MdBlockKind.table:
        return _table(b, base);

      case MdBlockKind.paragraph:
        return Text.rich(
          TextSpan(children: inlineSpans(b.text, base, onLink: onLink)),
          style: base,
        );
    }
  }
}

// ---------------------------------------------------------------- 解析

enum MdBlockKind { paragraph, heading, bullet, ordered, quote, code, hr, table }

class MdBlock {
  MdBlock(this.kind, this.text,
      {this.level = 0,
      this.index = 1,
      this.marker = '·',
      this.rows = const [],
      this.lang = ''});

  final MdBlockKind kind;
  final String text;
  final int level;
  final int index;
  final String marker;

  /// 表格专用：第一行是表头。text 为空时渲染器走这一支。
  final List<List<String>> rows;

  /// 围栏代码块的语言标记（```mermaid 里的 mermaid）
  final String lang;

  /// 与上一块之间留多少空隙
  // 段落内把行距收一点、块与块之间拉开 —— 这是排版的基本功：
  // 行距过大 + 段距过小，整块文字会糊成一片，读者找不到断句点。
  double get gapBefore => switch (kind) {
        MdBlockKind.heading => 15,
        MdBlockKind.hr => 14,
        MdBlockKind.code => 10,
        MdBlockKind.table => 12,
        MdBlockKind.paragraph => 10,
        _ => 4,
      };
}

/// 把 Markdown 切成块。故意不做全量语法（表格、脚注、HTML 都不认），
/// Agent 的输出用不到，认多了反而在误判上出错。
List<MdBlock> parseMarkdownBlocks(String src) {
  final out = <MdBlock>[];
  final lines = src.replaceAll('\r\n', '\n').split('\n');
  final para = <String>[];
  var inCode = false;
  var fenceLang = '';
  final code = <String>[];

  void flushPara() {
    if (para.isEmpty) return;
    out.add(MdBlock(MdBlockKind.paragraph, para.join('\n').trim()));
    para.clear();
  }

  List<String> splitRow(String row) {
    var t = row.trim();
    if (t.startsWith('|')) t = t.substring(1);
    if (t.endsWith('|')) t = t.substring(0, t.length - 1);
    return t.split('|').map((e) => e.trim()).toList();
  }

  for (var i = 0; i < lines.length; i++) {
    final raw = lines[i];
    final line = raw.trimRight();
    final t = line.trimLeft();

    // 围栏代码块
    if (t.startsWith('```')) {
      if (inCode) {
        out.add(MdBlock(MdBlockKind.code, code.join('\n'), lang: fenceLang));
        code.clear();
        fenceLang = '';
        inCode = false;
      } else {
        flushPara();
        inCode = true;
        fenceLang = t.substring(3).trim().toLowerCase();
      }
      continue;
    }
    if (inCode) {
      code.add(line);
      continue;
    }

    if (t.isEmpty) {
      flushPara();
      continue;
    }

    // 表格：以 | 开头，且下一行是 |---|---| 这种分隔行。
    // 知识库里导入的资料大量是表格，不认它就只能吐一堆竖线出来。
    if (t.startsWith('|') && i + 1 < lines.length) {
      final sep = lines[i + 1].trim();
      if (sep.contains('-') &&
          RegExp(r'^\|?[\s:\-|]+\|?$').hasMatch(sep)) {
        flushPara();
        final rows = <List<String>>[splitRow(t)];
        i++;                                   // 吃掉分隔行
        while (i + 1 < lines.length &&
            lines[i + 1].trim().startsWith('|')) {
          i++;
          rows.add(splitRow(lines[i].trim()));
        }
        out.add(MdBlock(MdBlockKind.table, '', rows: rows));
        continue;
      }
    }

    // 分隔线
    if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(t)) {
      flushPara();
      out.add(MdBlock(MdBlockKind.hr, ''));
      continue;
    }

    // 标题
    final h = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(t);
    if (h != null) {
      flushPara();
      out.add(MdBlock(MdBlockKind.heading, h.group(2)!.trim(),
          level: h.group(1)!.length));
      continue;
    }

    // 引用（连续多行合成一段）
    if (t.startsWith('>')) {
      flushPara();
      final body = t.replaceFirst(RegExp(r'^>\s?'), '');
      if (out.isNotEmpty && out.last.kind == MdBlockKind.quote) {
        out.last = MdBlock(MdBlockKind.quote, '${out.last.text} $body');
      } else {
        out.add(MdBlock(MdBlockKind.quote, body));
      }
      continue;
    }

    // 无序列表
    final b = RegExp(r'^([-*+])\s+(.*)$').firstMatch(t);
    if (b != null) {
      flushPara();
      out.add(MdBlock(MdBlockKind.bullet, b.group(2)!.trim(),
          marker: b.group(1) == '-' ? '·' : '·'));
      continue;
    }

    // 有序列表
    final o = RegExp(r'^(\d{1,3})[.)]\s+(.*)$').firstMatch(t);
    if (o != null) {
      flushPara();
      out.add(MdBlock(MdBlockKind.ordered, o.group(2)!.trim(),
          index: int.tryParse(o.group(1)!) ?? 1));
      continue;
    }

    // 普通段落：续上上一行（Markdown 里软换行合成一句）
    para.add(t);
  }

  if (inCode && code.isNotEmpty) {
    out.add(MdBlock(MdBlockKind.code, code.join('\n')));
  }
  flushPara();
  return out;
}

/// 行内语法 → 富文本片段。`***` 这类嵌套只处理最常见的一层。
List<InlineSpan> inlineSpans(String src,
    TextStyle base,
    {double? baseSize, Color? color, void Function(String target)? onLink}) {
  final spans = <InlineSpan>[];
  final pattern = RegExp(
    r'(\*\*[^*]+\*\*)'      // **粗**
    r'|(`[^`]+`)'            // `代码`
    r'|(~~[^~]+~~)'          // ~~删除~~
    r'|(\*[^*\n]+\*)'        // *斜*
    r'|(\[[^\]]+\]\([^)]*\))' // [文字](链接)
    r'|(\[\[[^\]]+\]\])'       // [[软链接]]
    ,
  );

  var cursor = 0;
  for (final m in pattern.allMatches(src)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: src.substring(cursor, m.start)));
    }
    final hit = m.group(0)!;
    if (hit.startsWith('**')) {
      spans.add(TextSpan(
        text: hit.substring(2, hit.length - 2),
        style: base.copyWith(fontWeight: FontWeight.w700, color: color ?? T.text),
      ));
    } else if (hit.startsWith('`')) {
      spans.add(TextSpan(
        text: hit.substring(1, hit.length - 1),
        style: base.copyWith(
          fontFamily: 'Consolas',
          fontFamilyFallback: const ['Courier New', 'monospace'],
          fontSize: (baseSize ?? base.fontSize ?? 13.5) - 1,
          backgroundColor: const Color(0x0F2A2723),
        ),
      ));
    } else if (hit.startsWith('~~')) {
      spans.add(TextSpan(
        text: hit.substring(2, hit.length - 2),
        style: base.copyWith(decoration: TextDecoration.lineThrough),
      ));
    } else if (hit.startsWith('*')) {
      spans.add(TextSpan(
        text: hit.substring(1, hit.length - 1),
        style: base.copyWith(fontStyle: FontStyle.italic),
      ));
    } else if (hit.startsWith('[[')) {
      // 软件内部的软链接：[[k004]] 知识库 / [[ch012@原文片段]] 正文
      final target = hit.substring(2, hit.length - 2).trim();
      if (onLink != null && target.isNotEmpty) {
        spans.add(WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: _LinkChip(target: target, onTap: () => onLink(target)),
        ));
      } else {
        // 没有 onLink 时退化成纯文字，但也取友好标签 ——
        // 显示 `k004#角色卡库` 这种原文对读者没有意义。
        final hash = target.indexOf('#');
        final label = hash >= 0 && hash < target.length - 1
            ? target.substring(hash + 1).trim()
            : target.split('@').first;
        spans.add(TextSpan(text: label, style: base.copyWith(color: T.accent)));
      }
    } else {
      // [文字](链接)：只留文字，链接在桌面端也点不出去，留着反而误导
      final label = RegExp(r'^\[([^\]]+)\]').firstMatch(hit)?.group(1) ?? hit;
      spans.add(TextSpan(
        text: label,
        style: base.copyWith(color: T.accent),
      ));
    }
    cursor = m.end;
  }
  if (cursor < src.length) {
    spans.add(TextSpan(text: src.substring(cursor)));
  }
  return spans;
}

/// 软链接芯片：`[[k004]]` / `[[ch012@原文片段]]`。
///
/// 用 WidgetSpan 而不是 TextSpan + recognizer：recognizer 要手动 dispose，
/// 放在无状态组件里必然泄漏；而且芯片的样式本身也比带下划线的文字更像"入口"。
class _LinkChip extends StatelessWidget {
  const _LinkChip({required this.target, required this.onTap});

  final String target;
  final VoidCallback onTap;

  /// 显示什么：**只显示目标本身**，不额外加「知识库 ·」「正文 ·」这种前缀。
  /// 之前那种写法凭空多四个字，比正文还占地方 —— 而 WPS 的超链接只是给文字
  /// 加个下划线，宽度和普通字完全一样。
  /// `k004#角色卡库` 取 `#` 后面的标题（更像人话，也更短）。
  String get _label {
    final hash = target.indexOf('#');
    if (hash >= 0 && hash < target.length - 1) {
      return target.substring(hash + 1).trim();
    }
    return target.split('@').first;
  }

  @override
  Widget build(BuildContext context) {
    // 和正文字号、宽度完全一致，只多一条下划线 —— 视觉上是"链接"，
    // 排版上是"普通文字"，不会再撑高行或挤掉半行内容。
    // **WidgetSpan 的宽度不受正文字流约束**：它按自身自然宽度占位，
    // 标签一长（`00 索引 | 小说写作文笔指导规范（总入口）`）就顶出整行，
    // 报 OVERFLOWED BY 1 PIXELS，还把前面的字挤得看不见。
    // 给它一个上限 + 省略号，链接再长也只是被截短，不会破坏排版。
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 180),
          child: Text(
            _label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: ui(11.5, color: T.accent).copyWith(
              decoration: TextDecoration.underline,
              decorationColor: T.accent.withValues(alpha: 0.35),
            ),
          ),
        ),
      ),
    );
  }
}

// ignore: unused_element
