import 'package:flutter/material.dart';

import 'ink_border.dart';
import 'ink_icons.dart';
import 'ink_wash.dart';
import 'theme.dart';

// ---------------------------------------------------------------- 纸面板

/// 纸面板：纸色底 + 毛边墨框。替换原来的 `Container + BoxDecoration(border:)`。
class InkPanel extends StatelessWidget {
  const InkPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.radius = T.panelRadius,
    this.fill = T.surface,
    this.borderColor = const Color(0x2A2A2723),
    this.seed = 11,
    this.shadow = true,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final Color fill;
  final Color borderColor;
  final int seed;
  final bool shadow;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(radius),
        boxShadow: shadow
            ? const [BoxShadow(color: Color(0x0D000000), blurRadius: 12, offset: Offset(0, 4))]
            : null,
      ),
      child: CustomPaint(
        painter: InkLineBorder(
          radius: radius,
          color: borderColor,
          seed: seed,
        ),
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

class InkLineBorder extends CustomPainter {
  const InkLineBorder({required this.radius, required this.color, required this.seed});

  final double radius;
  final Color color;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawPath(
      roughRoundRect(rect.deflate(0.5), radius, 1.2, seed),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant InkLineBorder old) =>
      old.radius != radius || old.color != color || old.seed != seed;
}

// ---------------------------------------------------------------- 按钮

enum InkButtonKind {
  /// 墨底纸字：一屏只该有一个
  ink,

  /// 纸底墨边：次要动作
  line,

  /// 只有字：轻动作
  text,
}

/// 水墨按钮。`line`/`text` 用毛边，`ink` 用实心墨块（实心块加毛边会显脏）。
class InkButton extends StatefulWidget {
  const InkButton({
    super.key,
    required this.label,
    this.onTap,
    this.icon,
    this.kind = InkButtonKind.line,
    this.dense = false,
    this.danger = false,
    this.expand = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final InkButtonKind kind;
  final bool dense;

  /// 危险动作：字用朱砂，边框跟着淡一点
  final bool danger;
  final bool expand;

  @override
  State<InkButton> createState() => _InkButtonState();
}

class _InkButtonState extends State<InkButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final danger = widget.danger;
    final fg = danger
        ? (enabled ? T.accent : T.textFaint)
        : (enabled ? T.text : T.textFaint);
    final padY = widget.dense ? 5.0 : 9.0;
    final padX = widget.dense ? 9.0 : 14.0;
    final fontSize = widget.dense ? 11.0 : 12.0;

    final label = Row(
      mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (widget.icon != null) ...[
          BrushIcon(
            widget.icon!,
            size: fontSize + 4,
            color: widget.kind == InkButtonKind.ink ? T.onAccent : fg,
          ),
          SizedBox(width: widget.dense ? 5 : 7),
        ],
        Text(
          widget.label,
          style: ui(fontSize,
              color: widget.kind == InkButtonKind.ink ? T.onAccent : fg,
              weight: FontWeight.w500),
        ),
      ],
    );

    if (widget.kind == InkButtonKind.text) {
      return MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: padX * 0.6, vertical: padY),
            decoration: BoxDecoration(
              color: _hover && enabled ? const Color(0x0F2A2723) : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: label,
          ),
        ),
      );
    }

    final solid = widget.kind == InkButtonKind.ink;
    final bg = solid
        ? (_hover && enabled ? const Color(0xFF3B3630) : const Color(0xFF2A2723))
        : (_hover && enabled ? const Color(0x0A2A2723) : Colors.transparent);

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: widget.expand ? double.infinity : null,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: CustomPaint(
            painter: solid
                ? null
                : InkLineBorder(
                    radius: 6,
                    color: danger
                        ? T.accent.withValues(alpha: enabled ? 0.45 : 0.18)
                        : const Color(0x332A2723),
                    seed: widget.label.hashCode & 0xffff,
                  ),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: padX, vertical: padY),
              child: label,
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 图标按钮

/// 方形图标按钮：平时只有图标，悬停浮出一块淡墨。
class InkIconButton extends StatefulWidget {
  const InkIconButton({
    super.key,
    required this.icon,
    this.onTap,
    this.tooltip,
    this.size = 28,
    this.iconSize = 17,
    this.color,
    this.danger = false,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final double size;
  final double iconSize;
  final Color? color;
  final bool danger;

  @override
  State<InkIconButton> createState() => _InkIconButtonState();
}

class _InkIconButtonState extends State<InkIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final base = widget.danger
        ? (enabled ? T.accent : T.textFaint)
        : (widget.color ?? (enabled ? T.textDim : T.textFaint));

    final body = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: _hover && enabled ? const Color(0x0F2A2723) : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Center(
            child: BrushIcon(
              widget.icon,
              size: widget.iconSize,
              color: _hover && enabled && !widget.danger ? T.text : base,
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip == null) return body;
    return Tooltip(message: widget.tooltip!, child: body);
  }
}

// ---------------------------------------------------------------- 小标签

/// 纸片小标签：代替 Chip / 圆角 pill。
class InkChip extends StatelessWidget {
  const InkChip({
    super.key,
    required this.label,
    this.onTap,
    this.active = false,
    this.icon,
    this.dense = false,
  });

  final String label;
  final VoidCallback? onTap;
  final bool active;
  final IconData? icon;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final fg = active ? T.onAccent : T.textDim;
    return MouseRegion(
      cursor: onTap == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: EdgeInsets.symmetric(
              horizontal: dense ? 7 : 10, vertical: dense ? 3 : 5),
          decoration: BoxDecoration(
            color: active ? const Color(0xFF2A2723) : const Color(0x0A2A2723),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                BrushIcon(icon!, size: 13, color: fg),
                const SizedBox(width: 5),
              ],
              Text(label, style: ui(dense ? 9.5 : 10.5, color: fg)),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 分隔

/// 一条墨线：中间实、两头虚，比 1px Divider 更像纸上的界栏。
class InkDivider extends StatelessWidget {
  const InkDivider({super.key, this.height = 12, this.indent = 0});

  final double height;
  final double indent;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: indent),
      child: SizedBox(
        height: height,
        child: Center(
          child: CustomPaint(
            size: Size.infinite,
            painter: _HairlinePainter(),
          ),
        ),
      ),
    );
  }
}

class _HairlinePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final paint = Paint()
      ..strokeWidth = 1
      ..shader = LinearGradient(
        colors: [
          const Color(0x002A2723),
          const Color(0x332A2723),
          const Color(0x332A2723),
          const Color(0x002A2723),
        ],
        stops: const [0.0, 0.12, 0.88, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, size.width, 1));
    canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
  }

  @override
  bool shouldRepaint(covariant _HairlinePainter old) => false;
}

// ---------------------------------------------------------------- 标题

/// 小标题：毛笔字 + 一道飞白，替掉原来的"加粗小字 + 细线"。
class InkSectionTitle extends StatelessWidget {
  const InkSectionTitle(this.text, {super.key, this.trailing, this.size = 14});

  final String text;
  final Widget? trailing;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          text,
          style: TextStyle(
            fontFamily: 'MaShanZheng',
            fontFamilyFallback: const ['KaiTi', '楷体', 'SimSun'],
            fontSize: size,
            height: 1.2,
            color: T.textDim,
          ),
        ),
        const SizedBox(width: 8),
        DryBrushLine(
          width: 56,
          height: 5,
          color: T.textFaint,
          seed: text.length * 7,
        ),
        const Spacer(),
        ?trailing,
      ],
    );
  }
}
