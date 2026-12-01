import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 手绘边框：直边被采样后加一点抖动，圆角保留 —— 像用尺子比着画、又手抖了半分。
///
/// 做成 [OutlinedBorder] 的好处很实在：对话框、弹出菜单、chip、卡片只要在主题里
/// 换一次 shape，全站立刻都是毛边，不用逐个去改 BoxDecoration。
class BrushBorder extends OutlinedBorder {
  const BrushBorder({
    this.radius = 8,
    this.seed = 11,
    this.roughness = 1.35,
    super.side = const BorderSide(color: Color(0x332A2723), width: 1),
  });

  final double radius;

  /// 同一处边框每次重绘都要长得一样，所以抖动来自固定种子
  final int seed;
  final double roughness;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.all(side.width);

  @override
  ShapeBorder scale(double t) => BrushBorder(
        radius: radius * t,
        seed: seed,
        roughness: roughness,
        side: side.scale(t),
      );

  @override
  BrushBorder copyWith({BorderSide? side, OutlinedBorder? shape, double? radius}) =>
      BrushBorder(
        radius: radius ?? this.radius,
        seed: seed,
        roughness: roughness,
        side: side ?? this.side,
      );

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      roughRoundRect(rect, radius, roughness, seed);

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      getOuterPath(rect.deflate(side.width), textDirection: textDirection);

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none || side.width <= 0) return;
    final path =
        getOuterPath(rect.deflate(side.width / 2), textDirection: textDirection);
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = side.width
        ..strokeJoin = StrokeJoin.round
        ..color = side.color,
    );
  }

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is BrushBorder) {
      return BrushBorder(
        radius: _lerp(a.radius, radius, t),
        seed: seed,
        roughness: roughness,
        side: BorderSide.lerp(a.side, side, t),
      );
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is BrushBorder) {
      return BrushBorder(
        radius: _lerp(radius, b.radius, t),
        seed: seed,
        roughness: roughness,
        side: BorderSide.lerp(side, b.side, t),
      );
    }
    return super.lerpTo(b, t);
  }

  @override
  bool operator ==(Object other) =>
      other is BrushBorder &&
      other.radius == radius &&
      other.seed == seed &&
      other.roughness == roughness &&
      other.side == side;

  @override
  int get hashCode => Object.hash(radius, seed, roughness, side);
}

double _lerp(double a, double b, double t) => a + (b - a) * t;

/// 圆角矩形，四条直边各切成若干段并抖动 ±[roughness]。
///
/// 只抖直边、不抖圆角：圆角一抖就糊成一团，直边抖一点才像手画的。
Path roughRoundRect(Rect r, double radius, double roughness, int seed) {
  final rnd = math.Random(seed);
  final rad = radius.clamp(0.0, math.min(r.width, r.height) / 2);
  final path = Path();

  Offset jitter(Offset p, double nx, double ny) {
    final d = (rnd.nextDouble() - 0.5) * 2 * roughness;
    return Offset(p.dx + nx * d, p.dy + ny * d);
  }

  void edge(Offset from, Offset to, double nx, double ny) {
    const segs = 4;
    for (var i = 1; i <= segs; i++) {
      final t = i / segs;
      final p =
          Offset(from.dx + (to.dx - from.dx) * t, from.dy + (to.dy - from.dy) * t);
      final j = i == segs ? p : jitter(p, nx, ny);
      path.lineTo(j.dx, j.dy);
    }
  }

  path.moveTo(r.left + rad, r.top);
  edge(Offset(r.left + rad, r.top), Offset(r.right - rad, r.top), 0, 1);
  path.arcToPoint(Offset(r.right, r.top + rad), radius: Radius.circular(rad));
  edge(Offset(r.right, r.top + rad), Offset(r.right, r.bottom - rad), 1, 0);
  path.arcToPoint(Offset(r.right - rad, r.bottom), radius: Radius.circular(rad));
  edge(Offset(r.right - rad, r.bottom), Offset(r.left + rad, r.bottom), 0, 1);
  path.arcToPoint(Offset(r.left, r.bottom - rad), radius: Radius.circular(rad));
  edge(Offset(r.left, r.bottom - rad), Offset(r.left, r.top + rad), 1, 0);
  path.arcToPoint(Offset(r.left + rad, r.top), radius: Radius.circular(rad));
  path.close();
  return path;
}
