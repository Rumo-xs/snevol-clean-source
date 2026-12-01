import 'package:flutter/material.dart';

/// 统一的动效参数。动效只做两件事：交代「从哪来」、回应「你碰了我」。
/// 不堆弹跳、不做无限循环——写作时屏幕上有东西一直在动很烦。
class M {
  static const fast = Duration(milliseconds: 120);
  static const base = Duration(milliseconds: 220);
  static const slow = Duration(milliseconds: 420);

  static const curve = Curves.easeOutCubic;
  static const curveInOut = Curves.easeInOutCubic;
}

/// 入场：淡入 + 轻微上移。delay 用于列表错峰。
class FadeSlideIn extends StatelessWidget {
  const FadeSlideIn({
    super.key,
    required this.child,
    this.delay = Duration.zero,
    this.offset = 8,
  });

  final Widget child;
  final Duration delay;
  final double offset;

  @override
  Widget build(BuildContext context) {
    final total = M.base + delay;
    final start = total.inMilliseconds == 0
        ? 0.0
        : delay.inMilliseconds / total.inMilliseconds;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: total,
      curve: Interval(start.clamp(0.0, 0.9), 1, curve: M.curve),
      builder: (_, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, (1 - t) * offset), child: child),
      ),
      child: child,
    );
  }
}

/// 悬停：轻微抬起 + 描边变亮。用于书卡、列表项。
class HoverLift extends StatefulWidget {
  const HoverLift({
    super.key,
    required this.child,
    this.scale = 1.006,
    this.lift = 2,
    this.enabled = true,
  });

  final Widget child;
  final double scale;
  final double lift;
  final bool enabled;

  @override
  State<HoverLift> createState() => _HoverLiftState();
}

class _HoverLiftState extends State<HoverLift> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final on = _hover && widget.enabled;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: on ? 1 : 0),
        duration: M.fast,
        curve: M.curve,
        builder: (_, t, child) => Transform.translate(
          offset: Offset(0, -widget.lift * t),
          child: Transform.scale(
            scale: 1 + (widget.scale - 1) * t,
            child: child,
          ),
        ),
        child: widget.child,
      ),
    );
  }
}

/// 页面切换：淡入 + 4px 上移。比默认的硬切安静。
class FadePageTransition extends StatelessWidget {
  const FadePageTransition({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return FadeSlideIn(offset: 4, child: child);
  }
}

/// 数字/文字的柔和变化：换值时淡一下，不要跳。
class SoftSwap extends StatelessWidget {
  const SoftSwap({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: M.fast,
      switchInCurve: M.curve,
      switchOutCurve: M.curve,
      child: child,
    );
  }
}
