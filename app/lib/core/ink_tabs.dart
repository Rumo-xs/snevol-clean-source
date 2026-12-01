import 'package:flutter/material.dart';

import 'ink_border.dart';

/// 古籍版式的一整块「版框」：**四周双边 + 界行**。
///
/// 上一版把每一格单独套一个框、还在框上加鱼尾，结果是五个互不相干的方盒子，
/// 整体关系没了。古籍不是这么排的 —— 整页只有**一个**版框（四周双边），
/// 里面用**界行**（细直线）把内容分成若干栏，栏与栏之间靠线分隔，不靠框。
///
/// 所以这里画的是：一整圈双线框 + count-1 条界行。选中态由里面那格自己表达。
class ClassicGroup extends StatelessWidget {
  const ClassicGroup({
    super.key,
    required this.child,
    required this.count,
    required this.itemExtent,
    this.axis = Axis.vertical,
    this.padding = const EdgeInsets.all(5),
    this.seed = 17,
  });

  final Widget child;

  /// 格数：界行数 = count - 1
  final int count;

  /// 每格在 [axis] 方向上的尺寸（竖排是高度，横排是宽度）
  final double itemExtent;

  final Axis axis;

  /// 内容与内框之间留的空隙
  final EdgeInsets padding;
  final int seed;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _GroupPainter(
        count: count,
        itemExtent: itemExtent,
        axis: axis,
        padding: padding,
        seed: seed,
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

class _GroupPainter extends CustomPainter {
  _GroupPainter({
    required this.count,
    required this.itemExtent,
    required this.axis,
    required this.padding,
    required this.seed,
  });

  final int count;
  final double itemExtent;
  final Axis axis;
  final EdgeInsets padding;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    final ink = const Color(0xFF2A2723);
    final outer = (Offset.zero & size).deflate(0.5);
    if (outer.width < 12 || outer.height < 12) return;

    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..strokeJoin = StrokeJoin.round;

    // 外框重、内框轻 —— 四周双边的层次就在这一粗一细上
    canvas.drawPath(
      roughRoundRect(outer, 2, 0.85, seed),
      line..color = ink.withValues(alpha: 0.42),
    );
    canvas.drawPath(
      roughRoundRect(outer.deflate(3), 1.6, 0.7, seed + 5),
      line..color = ink.withValues(alpha: 0.20),
    );

    // 界行：只画在内容区里，两端不顶到内框，留出气口
    if (count < 2) return;
    final rule = Paint()
      ..strokeWidth = 1
      ..strokeCap = StrokeCap.round
      ..color = ink.withValues(alpha: 0.16);

    final top = padding.top;
    final left = padding.left;
    const inset = 6.0;
    for (var i = 1; i < count; i++) {
      final at = itemExtent * i;
      if (axis == Axis.vertical) {
        final y = top + at;
        if (y <= top + 2 || y >= size.height - padding.bottom - 2) continue;
        canvas.drawLine(
          Offset(left + inset, y),
          Offset(size.width - padding.right - inset, y),
          rule,
        );
      } else {
        final x = left + at;
        if (x <= left + 2 || x >= size.width - padding.right - 2) continue;
        canvas.drawLine(
          Offset(x, top + inset),
          Offset(x, size.height - padding.bottom - inset),
          rule,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GroupPainter old) =>
      old.count != count ||
      old.itemExtent != itemExtent ||
      old.axis != axis ||
      old.seed != seed;
}
