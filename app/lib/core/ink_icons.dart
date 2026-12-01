import 'package:flutter/material.dart';

import 'theme.dart';

/// 水墨图标：把 Material 的语义图标换成**毛笔写的汉字**和**几笔枯笔**。
///
/// 为什么不上图标字体或手绘 78 个 path：这套 UI 的图标本来就承担"意思"，
/// 而汉字表意比抽象线条更准。一个字就是一枚小小的题签，和印章、竖排落款
/// 是同一套语言；而折角、箭头、叉这类方向符号用两笔枯笔比造字更好看。
///
/// 未登记的图标**不会消失**，退回原来的 Material 字形（染成墨色），
/// 保证任何漏网的地方都还能看、还能点。
class BrushIcon extends StatelessWidget {
  const BrushIcon(
    this.icon, {
    super.key,
    this.size,
    this.color,
    this.strokeWidth,
  });

  final IconData? icon;
  final double? size;
  final Color? color;

  /// 笔触类图标的线宽，默认按 size 推
  final double? strokeWidth;

  static const _brushFont = 'MaShanZheng';

  /// 语义 → 汉字。挑字原则：一眼能认、笔画别太密（小字号会糊）。
  // 不能是 const：IconData 重写了 ==，常量 map 的键不允许这样
  static final _glyphs = <IconData, String>{
    // —— 导航 ——
    Icons.wb_twilight: '归',
    Icons.menu_book_outlined: '书',
    Icons.menu_book: '书',
    Icons.local_library_outlined: '书',
    Icons.library_books_outlined: '书',
    Icons.auto_stories_outlined: '书',
    Icons.edit_outlined: '写',
    Icons.edit_note: '写',
    Icons.account_tree_outlined: '图',
    Icons.route_outlined: '图',
    Icons.alt_route: '图',
    Icons.call_split: '图',
    Icons.hub_outlined: '器',
    Icons.settings_outlined: '设',
    Icons.tune: '调',
    Icons.extension_outlined: '件',

    // —— 动作 ——
    Icons.add: '加',
    Icons.add_circle_outline: '加',
    Icons.playlist_add: '加',
    Icons.remove: '减',
    Icons.horizontal_rule: '减',
    Icons.delete_outline: '删',
    Icons.delete_sweep_outlined: '删',
    Icons.search: '寻',
    Icons.manage_search: '寻',
    Icons.find_replace: '替',
    Icons.travel_explore: '寻',
    Icons.refresh: '新',
    Icons.check: '对',
    Icons.check_rounded: '对',
    Icons.check_circle: '对',
    Icons.check_circle_outline: '对',
    Icons.upload_file: '入',
    Icons.file_download_outlined: '出',
    Icons.output_rounded: '出',
    Icons.cloud_download_outlined: '云',
    Icons.archive_outlined: '收',
    Icons.unarchive_outlined: '启',
    Icons.inbox_outlined: '收',
    Icons.download_done: '存',
    Icons.save_outlined: '存',
    Icons.description_outlined: '文',
    Icons.article_outlined: '文',
    Icons.article: '文',
    Icons.file_open_outlined: '文',
    Icons.receipt_long_outlined: '文',
    Icons.folder_open: '夹',
    Icons.folder_open_outlined: '夹',
    Icons.visibility_outlined: '看',
    Icons.visibility_off_outlined: '隐',
    Icons.block: '禁',
    Icons.gpp_maybe_outlined: '警',
    Icons.gpp_maybe: '警',
    Icons.undo: '退',
    Icons.redo: '进',
    Icons.history: '旧',
    Icons.bolt: '疾',
    Icons.fact_check_outlined: '审',
    Icons.monitor_heart_outlined: '检',
    Icons.auto_fix_high: '修',
    Icons.auto_fix_high_outlined: '修',
    Icons.auto_awesome_outlined: '灵',
    Icons.touch_app_outlined: '点',
    Icons.layers_outlined: '层',
    Icons.view_agenda_outlined: '层',
    Icons.crop_square: '框',
    Icons.content_paste: '贴',
    Icons.title: '题',
    Icons.format_quote: '引',
    Icons.format_list_bulleted: '列',
    Icons.format_indent_increase: '缩',
    Icons.check_box: '实',
    Icons.check_box_outline_blank: '空',
    Icons.radio_button_unchecked: '空',
    Icons.stop_rounded: '止',
    Icons.play_arrow_rounded: '行',
    // —— 有声小说 ——
    // 用单字而不是播放三角：这一条的其它按钮全是汉字，混一个几何图标会很跳。
    Icons.record_voice_over: '声',
    Icons.graphic_eq: '波',
    Icons.replay: '重',
    Icons.volume_up_rounded: '听',
    Icons.audiotrack: '音',
  };

  /// 方向/符号 → 笔触。这类用字反而怪（折角写成字没人认），两笔枯笔更准。
  static final _strokes = <IconData, _Stroke>{
    Icons.close: _Stroke.cross,
    Icons.expand_more: _Stroke.chevronDown,
    Icons.keyboard_arrow_down: _Stroke.chevronDown,
    Icons.expand_less: _Stroke.chevronUp,
    Icons.keyboard_arrow_up: _Stroke.chevronUp,
    Icons.chevron_right: _Stroke.chevronRight,
    Icons.arrow_forward: _Stroke.arrowRight,
    Icons.arrow_upward_rounded: _Stroke.arrowUp,
    Icons.arrow_downward: _Stroke.arrowDown,
    Icons.more_horiz: _Stroke.dots,
    Icons.add: _Stroke.plus,
  };

  @override
  Widget build(BuildContext context) {
    final s = size ?? 18;
    final c = color ?? T.text;
    final glyphIcon = icon;
    if (glyphIcon == null) return SizedBox(width: s, height: s);

    final stroke = _strokes[glyphIcon];
    if (stroke != null) {
      return SizedBox(
        width: s,
        height: s,
        child: CustomPaint(
          painter: _StrokePainter(
            kind: stroke,
            color: c,
            width: strokeWidth ?? (s * 0.075).clamp(1.0, 2.2),
          ),
        ),
      );
    }

    final glyph = _glyphs[glyphIcon];
    if (glyph == null) {
      // 没登记的：保留原字形，但染成墨色，绝不至于空白或错位
      return Icon(glyphIcon, size: s, color: c);
    }

    return SizedBox(
      width: s,
      height: s,
      child: Center(
        child: Text(
          glyph,
          style: TextStyle(
            fontFamily: _brushFont,
            fontFamilyFallback: const ['KaiTi', '楷体', 'SimSun'],
            // 汉字做图标要略小一点才和原来的图标视觉等重
            fontSize: s * 0.98,
            height: 1.0,
            color: c,
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
      ),
    );
  }
}

enum _Stroke { cross, chevronDown, chevronUp, chevronRight, arrowRight, arrowUp, arrowDown, dots, plus }

class _StrokePainter extends CustomPainter {
  _StrokePainter({required this.kind, required this.color, required this.width});

  final _Stroke kind;
  final Color color;
  final double width;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = width;

    final w = size.width;
    final h = size.height;
    final m = w * 0.26; // 留白：满格会显得笨

    Path path;
    switch (kind) {
      case _Stroke.cross:
        path = Path()
          ..moveTo(m, m)
          ..lineTo(w - m, h - m)
          ..moveTo(w - m, m)
          ..lineTo(m, h - m);
      case _Stroke.chevronDown:
        path = Path()
          ..moveTo(m, h * 0.40)
          ..lineTo(w / 2, h * 0.62)
          ..lineTo(w - m, h * 0.40);
      case _Stroke.chevronUp:
        path = Path()
          ..moveTo(m, h * 0.62)
          ..lineTo(w / 2, h * 0.40)
          ..lineTo(w - m, h * 0.62);
      case _Stroke.chevronRight:
        path = Path()
          ..moveTo(w * 0.40, m)
          ..lineTo(w * 0.62, h / 2)
          ..lineTo(w * 0.40, h - m);
      case _Stroke.arrowRight:
        path = Path()
          ..moveTo(m, h / 2)
          ..lineTo(w - m, h / 2)
          ..moveTo(w - m - w * 0.16, h / 2 - w * 0.16)
          ..lineTo(w - m, h / 2)
          ..lineTo(w - m - w * 0.16, h / 2 + w * 0.16);
      case _Stroke.arrowUp:
        path = Path()
          ..moveTo(w / 2, h - m)
          ..lineTo(w / 2, m)
          ..moveTo(w / 2 - w * 0.16, m + w * 0.16)
          ..lineTo(w / 2, m)
          ..lineTo(w / 2 + w * 0.16, m + w * 0.16);
      case _Stroke.arrowDown:
        path = Path()
          ..moveTo(w / 2, m)
          ..lineTo(w / 2, h - m)
          ..moveTo(w / 2 - w * 0.16, h - m - w * 0.16)
          ..lineTo(w / 2, h - m)
          ..lineTo(w / 2 + w * 0.16, h - m - w * 0.16);
      case _Stroke.dots:
        canvas.drawCircle(Offset(w * 0.5, h * 0.5), width * 0.9, Paint()..color = color);
        canvas.drawCircle(Offset(w * 0.24, h * 0.5), width * 0.9, Paint()..color = color);
        canvas.drawCircle(Offset(w * 0.76, h * 0.5), width * 0.9, Paint()..color = color);
        return;
      case _Stroke.plus:
        path = Path()
          ..moveTo(w / 2, m)
          ..lineTo(w / 2, h - m)
          ..moveTo(m, h / 2)
          ..lineTo(w - m, h / 2);
    }
    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(covariant _StrokePainter old) =>
      old.color != color || old.width != width || old.kind != kind;
}
