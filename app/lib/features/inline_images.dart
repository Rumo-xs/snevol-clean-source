/// 正文里的插图：把 `![标题](images/xxx.png)` **就地渲染成一条图片条**。
///
/// 为什么不把图直接铺进文字流：正文是一个 `EditableText`，它的 controller
/// 是纯字符串，不接受 `WidgetSpan`。硬要图文混排就得换富文本内核
/// （见 docs/RICH_TEXT_ROADMAP.md），那会连带推翻撤销栈、TTS 分段、选区生图。
///
/// 这里的做法是在标记那一行**盖一条不透明的图片条**（高度≈行高，不压下一行）：
/// 用户看到的是图 + 标题 + 排版参数，不再是 markdown 明文；点击看大图，
/// 右侧菜单能改尺寸/对齐/删除。标记本身仍留在文本里，导出与别的端通用。
///
/// 语法：`![标题|w=60|align=center](images/x.png)`
/// - w: 40 / 60 / 80 / 100（导出时的宽度百分比）
/// - align: left / center / right
library;

import 'dart:io';

import 'inline_image_card.dart';

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/local_engine.dart';
import '../core/theme.dart';

class InlineImageLayer extends StatefulWidget {
  const InlineImageLayer({
    super.key,
    required this.state,
    required this.text,
    required this.style,
    required this.width,
  });

  final AppState state;
  final String text;
  final TextStyle style;
  final double width;

  static final RegExp mark = RegExp(r'!\[([^\]]*)\]\(([^)]+)\)');

  /// 各宽度档的目标高度（像素）。正文留的空行不够时会被压缩，
  /// 见 `_ImageCard` 的 `tight` 提示 —— 不压字是硬约束。
  static const Map<int, double> heights = {40: 160, 60: 240, 80: 320, 100: 400};

  /// `标题|w=60|align=center` → (标题, 参数 map)
  static (String, Map<String, String>) parseLabel(String raw) {
    final parts = raw.split('|');
    final opts = <String, String>{};
    for (final p in parts.skip(1)) {
      final i = p.indexOf('=');
      if (i > 0) opts[p.substring(0, i).trim()] = p.substring(i + 1).trim();
    }
    return (parts.first.trim(), opts);
  }

  /// 改一条标记的排版参数。界面与 agent 工具共用同一套语法。
  static String rewrite(String markdown, String? w, String? align) {
    final m = mark.firstMatch(markdown);
    if (m == null) return markdown;
    final (title, opts) = parseLabel(m.group(1) ?? '');
    if (w != null) opts['w'] = w;
    if (align != null) opts['align'] = align;
    final buf = StringBuffer(title);
    for (final e in opts.entries) {
      buf.write('|${e.key}=${e.value}');
    }
    final label = m.group(1) ?? '';
    return markdown.replaceRange(
      m.start + 2,
      m.start + 2 + label.length,
      buf.toString(),
    );
  }

  @override
  State<InlineImageLayer> createState() => _InlineImageLayerState();
}

class _InlineImageLayerState extends State<InlineImageLayer> {
  bool _rescheduled = false;

  void _retryAfterLayout() {
    if (_rescheduled) return;
    _rescheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rescheduled = false;
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final text = widget.text;
    if (text.isEmpty) return const SizedBox.shrink();
    final marks = InlineImageLayer.mark.allMatches(text).toList();
    if (marks.isEmpty) return const SizedBox.shrink();

    final re = state.editorKey.currentState?.renderEditable;
    if (re == null || !re.hasSize) {
      _retryAfterLayout();
      return const SizedBox.shrink();
    }

    final cards = <Widget>[];
    for (final m in marks) {
      final caret = re.getLocalRectForCaret(
        TextPosition(offset: m.start, affinity: TextAffinity.upstream),
      );
      final lineH = caret.height < 8 ? 8.0 : caret.height;
      // 正文为这张图留了几行空 —— 图片只能占这段真实像素，不能压字。
      final blanks = _trailingBlanks(text, m.end);
      final avail = (1 + blanks) * lineH;
      final (title, opts) = InlineImageLayer.parseLabel(m.group(1) ?? '');
      final path = _resolve((m.group(2) ?? '').trim());
      final w = int.tryParse(opts['w'] ?? '') ?? 60;
      final align = opts['align'] ?? 'center';
      final target = InlineImageLayer.heights[w] ?? 240.0;
      final h = (avail - 6).clamp(56.0, target).toDouble();
      final cw = re.size.width * w / 100;
      final left = switch (align) {
        'left' => 0.0,
        'right' => re.size.width - cw,
        _ => (re.size.width - cw) / 2,
      };
      final tight = avail - 6 < target;

      cards.add(
        Positioned(
          left: left,
          top: caret.top,
          width: cw,
          height: h,
          child: ImageCard(
            path: path,
            title: title,
            width: w,
            align: align,
            tight: tight,
            blanks: blanks,
            onPreview: () => _preview(context, path, title),
            onChange: (nw, na) => _rewriteMark(state, m, nw, na),
            onDelete: () => _deleteMark(state, m),
            onPad: () => _padBlanks(state, m),
          ),
        ),
      );
    }
    return Stack(clipBehavior: Clip.none, children: cards);
  }

  /// 标记后面跟了几个空行（空格/制表符不算内容）。
  int _trailingBlanks(String text, int from) {
    var n = 0;
    var i = from;
    while (i < text.length) {
      final c = text[i];
      if (c == '\n') {
        n++;
        i++;
      } else if (c == ' ' || c == '\t' || c == '\r') {
        i++;
      } else {
        break;
      }
    }
    return n;
  }

  /// 相对路径按"书目录"解析。
  String _resolve(String rel) {
    if (rel.isEmpty) return '';
    if (rel.startsWith('http') || rel.startsWith('/') || rel.contains(':')) {
      return rel;
    }
    final root = LocalEngineHost.projectsRoot;
    final pid = widget.state.currentProject?.id;
    if (root.isEmpty || pid == null) return '';
    return '$root/$pid/$rel'.replaceAll('\\', '/');
  }

  void _editMark(AppState state, Match m, String next) {
    final editor = state.editor;
    final text = editor.text;
    editor.value = TextEditingValue(
      text: text.replaceRange(m.start, m.end, next),
      selection: TextSelection.collapsed(offset: m.start + next.length),
    );
    state.markDirty();
  }

  void _rewriteMark(AppState state, Match m, int w, String align) {
    final raw = widget.text.substring(m.start, m.end);
    _editMark(state, m, InlineImageLayer.rewrite(raw, '$w', align));
  }

  void _deleteMark(AppState state, Match m) => _editMark(state, m, '');

  /// 给图片补足留白。
  ///
  /// 早期版本的插图只在标记后跟一个换行，图片层能占的高度就只有一行 ——
  /// 用户看到的就是"一条小横条"。这个动作把后面的空行补到 8 行（默认行高约 250px），
  /// 图片立刻变成一块真正的插图。**只补空行，不动正文文字。**
  void _padBlanks(AppState state, Match m) {
    final text = state.editor.text;
    var i = m.end;
    var blanks = 0;
    while (i < text.length) {
      final c = text[i];
      if (c == '\n') {
        blanks++;
        i++;
      } else if (c == ' ' || c == '\t' || c == '\r') {
        i++;
      } else {
        break;
      }
    }
    const want = 8;
    if (blanks >= want) return;
    final need = want - blanks;
    final next = text.replaceRange(m.end, m.end, '\n' * need);
    state.editor.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: m.end + need),
    );
    state.markDirty();
  }

  void _preview(BuildContext context, String path, String label) {
    if (path.isEmpty || !File(path).existsSync()) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('图片找不到：$path', style: ui(11))));
      return;
    }
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.72),
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: InteractiveViewer(
                  maxScale: 4,
                  child: Image.file(File(path), fit: BoxFit.contain),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              label.isEmpty ? '插图' : label,
              style: ui(11.5, color: const Color(0xFFF5F1E8)),
            ),
          ],
        ),
      ),
    );
  }
}
