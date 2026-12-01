/// 底部工具栏的按钮原子。抽出来是因为这一条现在有两栏（音频 / 文字），
/// 两栏必须长得一样 —— 各写一套的话，圆角、悬停色、图标尺寸迟早会漂。
library;

import 'package:flutter/material.dart';

import '../core/ink_icons.dart';
import '../core/theme.dart';
import '../core/touch.dart';

class BarIconBtn extends StatefulWidget {
  const BarIconBtn({
    super.key,
    required this.icon,
    required this.tip,
    required this.onTap,
    this.enabled = true,
    this.color,
  });

  final IconData icon;
  final String tip;
  final VoidCallback onTap;
  final bool enabled;
  final Color? color;

  @override
  State<BarIconBtn> createState() => _BarIconBtnState();
}

class _BarIconBtnState extends State<BarIconBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final base = widget.color ?? T.textDim;
    final color = !widget.enabled ? T.textFaint.withValues(alpha: 0.5) : (_hover ? T.accent : base);
    return Tooltip(
      message: widget.tip,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.enabled ? widget.onTap : null,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: Touch.btnW,
            height: Touch.btnH,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _hover && widget.enabled ? T.surfaceHover : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: BrushIcon(widget.icon, size: Touch.iconSize, color: color),
          ),
        ),
      ),
    );
  }
}

class BarTextBtn extends StatefulWidget {
  const BarTextBtn({
    super.key,
    required this.label,
    required this.tip,
    required this.onTap,
    this.enabled = true,
    this.bold = false,
    this.italic = false,
    this.accent = false,
  });

  final String label;
  final String tip;
  final VoidCallback onTap;
  final bool enabled;
  final bool bold;
  final bool italic;

  /// 强调态：音频那一栏的「配音」用它，视觉上和格式按钮分开。
  final bool accent;

  @override
  State<BarTextBtn> createState() => _BarTextBtnState();
}

class _BarTextBtnState extends State<BarTextBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final color = !widget.enabled
        ? T.textFaint.withValues(alpha: 0.5)
        : widget.accent
            ? (_hover ? T.accent : T.accent.withValues(alpha: 0.85))
            : (_hover ? T.accent : T.textDim);
    return Tooltip(
      message: widget.tip,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.enabled ? widget.onTap : null,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: Touch.btnH,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _hover && widget.enabled ? T.surfaceHover : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              widget.label,
              style: ui(Touch.on ? 13 : 11.5,
                      color: color,
                      weight: widget.bold ? FontWeight.w700 : FontWeight.w500)
                  .copyWith(fontStyle: widget.italic ? FontStyle.italic : FontStyle.normal),
            ),
          ),
        ),
      ),
    );
  }
}

/// 组内细分隔：短、浅，只用来分组，不承担"分栏"的语义。
class BarSep extends StatelessWidget {
  const BarSep({super.key});

  @override
  Widget build(BuildContext context) => Container(
        width: 1,
        height: 16,
        margin: const EdgeInsets.symmetric(horizontal: 6),
        color: T.border,
      );
}

/// 分栏分隔：比组内分隔更高、两端带渐隐，明确把工具栏切成两半。
class BarVDivider extends StatelessWidget {
  const BarVDivider({super.key});

  @override
  Widget build(BuildContext context) => Container(
        width: 1,
        height: Touch.on ? 30 : 22,
        margin: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              T.border.withValues(alpha: 0.0),
              T.borderStrong,
              T.border.withValues(alpha: 0.0),
            ],
          ),
        ),
      );
}
