import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'ink_wash.dart';
import 'theme.dart';

/// 水墨标题：墨晕托底 + 毛笔楷书 + 一道飞白收笔。
///
/// 字体是**随包分发**的马善政毛笔楷书（SIL OFL）。早先用 `fontFamilyFallback`
/// 指望系统里有行楷/隶书，本机只装了楷体，实测直接退成了黑体 —— 所以改成内嵌，
/// 不再看系统脸色。
class InkTitle extends StatelessWidget {
  const InkTitle(
    this.text, {
    super.key,
    this.size = 44,
    this.rule = true,
    this.color = const Color(0xFF221E19),
  });

  final String text;
  final double size;

  /// 是否画下面那道飞白横。
  final bool rule;
  final Color color;

  static const brush = 'MaShanZheng';
  static const _fallback = <String>['KaiTi', '楷体', 'STKaiti', 'SimSun'];

  static TextStyle style(double size, {Color? color}) => TextStyle(
        fontFamily: brush,
        fontFamilyFallback: _fallback,
        fontSize: size,
        height: 1.24,
        letterSpacing: size * 0.035,
        color: color ?? const Color(0xFF221E19),
      );

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 720),
      curve: Curves.easeOutCubic,
      builder: (_, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, (1 - t) * 12), child: child),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 墨晕：压在字后面，像刚写完还没干
          Positioned(
            left: -size * 0.24,
            top: -size * 0.18,
            child: _Halo(size: size * 1.6, opacity: 0.145),
          ),
          Positioned(
            left: size * 0.52,
            top: size * 0.02,
            child: _Halo(size: size * 1.0, opacity: 0.105),
          ),
          Positioned(
            left: size * 1.30,
            top: -size * 0.14,
            child: _Halo(size: size * 0.8, opacity: 0.075),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                text,
                style: style(size, color: color).copyWith(
                  shadows: [
                    // 贴身的淡墨：笔画边缘"洇"一点点
                    Shadow(
                      color: const Color(0xFF2B2620).withValues(alpha: 0.12),
                      blurRadius: size * 0.05,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
              ),
              if (rule) ...[
                SizedBox(height: size * 0.015),
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    DryBrushLine(
                      // 长度贴着题字走（约一个字宽 0.90），再长就变成"下划线"了
                      width: size * (0.50 + text.length * 0.90),
                      height: size * 0.085,
                      seed: text.length * 17 + 5,
                    ),
                    // 墨点：笔尖甩出来的飞沫，几粒就够，多了就假
                    Positioned(
                      left: size * (0.42 + text.length * 0.90),
                      top: -size * 0.02,
                      child: _Splatter(size: size, seed: text.length * 31 + 9),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _Halo extends StatelessWidget {
  const _Halo({required this.size, required this.opacity});

  final double size;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    return InkBlot(
      size: Size(size, size * 0.78),
      alpha: opacity,
      blur: size * 0.13,
      seed: (size * 13).round(),
    );
  }
}

/// 笔尖甩出的墨点：3–5 粒，大小递减。
class _Splatter extends StatelessWidget {
  const _Splatter({required this.size, required this.seed});

  final double size;
  final int seed;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(
        size: Size(size * 0.55, size * 0.30),
        painter: _SplatterPainter(size: size, seed: seed),
      ),
    );
  }
}

class _SplatterPainter extends CustomPainter {
  _SplatterPainter({required this.size, required this.seed});

  final double size;
  final int seed;

  @override
  void paint(Canvas canvas, Size s) {
    final rnd = math.Random(seed);
    final paint = Paint();
    for (var i = 0; i < 5; i++) {
      final r = size * (0.018 + rnd.nextDouble() * 0.030) * (1 - i * 0.12);
      paint.color = const Color(0xFFB0342A)
          .withValues(alpha: 0.42 - i * 0.06);
      canvas.drawCircle(
        Offset(rnd.nextDouble() * s.width, rnd.nextDouble() * s.height),
        r,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SplatterPainter old) => old.seed != seed;
}

/// 页面里成段落的"题跋"：竖排干支 + 季节 + 一方印。
class InkColophon extends StatelessWidget {
  const InkColophon({super.key, this.size = 58});

  final double size;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        VerticalText(
          '${ganZhiYear(now)}${seasonWord(now)}',
          size: 10.5,
          color: T.textFaint,
          gap: 3,
        ),
        const SizedBox(width: 10),
        InkSeal(size: size, opacity: 0.8),
      ],
    );
  }
}
