import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'theme.dart';

/// 一整套"画出来的"水墨元素：宣纸、泼墨、远山、印章、飞白、竖排题款。
///
/// 为什么不用图片：一张背景图在任何窗口尺寸下都会拉伸变形，而且和纸白主题的
/// 色温对不齐。这里全部用 CustomPainter 现画 —— 尺寸自适应、可无限缩放、
/// 每台机器都长得一样，也不占包体。
///
/// 所有随机量都用固定种子，刷新不会"抖"。

const _inkBase = Color(0xFF2A2723);

// ---------------------------------------------------------------- 铺底

/// 整页铺底：宣纸纹 + 远山 + 两团泼墨。
///
/// 放在页面的 Stack 最底层，`Positioned.fill`，内容压在上面滚动。
class InkBackdrop extends StatelessWidget {
  const InkBackdrop({super.key, this.seed = 8137, this.mountains = true});

  final int seed;
  final bool mountains;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _BackdropPainter(seed: seed, mountains: mountains),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _BackdropPainter extends CustomPainter {
  _BackdropPainter({required this.seed, required this.mountains});

  final int seed;
  final bool mountains;

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(seed);
    _paper(canvas, size, rnd);
    _blots(canvas, size, rnd);
    if (mountains) _ranges(canvas, size, rnd);
  }

  /// 宣纸：一层暖白渐变 + 细纤维 + 极淡的杂点。
  void _paper(Canvas canvas, Size size, math.Random rnd) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFFFFDF8), Color(0xFFF6F1E6), Color(0xFFF1EBDD)],
          stops: [0.0, 0.55, 1.0],
        ).createShader(rect),
    );

    // 纤维：短、斜、几乎看不见。多了会脏，少了没有纸感 —— 2600 根是试出来的。
    final fiber = Paint()
      ..strokeWidth = 0.7
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 2600; i++) {
      final x = rnd.nextDouble() * size.width;
      final y = rnd.nextDouble() * size.height;
      final len = 2 + rnd.nextDouble() * 11;
      final up = rnd.nextBool();
      fiber.color = const Color(0xFF9A8A6B).withValues(alpha: 0.02 + rnd.nextDouble() * 0.035);
      canvas.drawLine(
        Offset(x, y),
        Offset(x + (rnd.nextDouble() - 0.3) * len, y + (up ? -1 : 1) * len * 0.35),
        fiber,
      );
    }

    // 纸屑/杂点：让平涂区域不至于"塑料感"
    final speck = Paint();
    for (var i = 0; i < 320; i++) {
      speck.color = const Color(0xFF7A6A4E)
          .withValues(alpha: 0.02 + rnd.nextDouble() * 0.05);
      canvas.drawCircle(
        Offset(rnd.nextDouble() * size.width, rnd.nextDouble() * size.height),
        0.5 + rnd.nextDouble() * 0.9,
        speck,
      );
    }
  }

  /// 泼墨：边缘用正弦扰动，再套一层高斯模糊，才不会像"圆形的渐变"。
  void _blots(Canvas canvas, Size size, math.Random rnd) {
    final blots = <(double, double, double, double)>[
      // (x%, y%, 半径%, 浓度) —— 第一团压在问候语后面，标题才像"写"在湿纸上
      (0.10, 0.07, 0.24, 0.075),
      (0.82, 0.10, 0.16, 0.030),
      (0.74, 0.44, 0.22, 0.045),
      (0.34, 0.66, 0.16, 0.028),
    ];
    for (final (fx, fy, fr, alpha) in blots) {
      final c = Offset(size.width * fx, size.height * fy);
      final r = size.shortestSide * fr;
      final path = _blobPath(c, r, rnd);
      canvas.drawPath(
        path,
        Paint()
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 26)
          ..shader = RadialGradient(
            colors: [
              _inkBase.withValues(alpha: alpha),
              _inkBase.withValues(alpha: alpha * 0.45),
              _inkBase.withValues(alpha: 0),
            ],
            stops: const [0.0, 0.55, 1.0],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }
  }

  /// 远山：三层，越远越淡越糊。这是"水墨"最容易被一眼认出来的符号。
  void _ranges(Canvas canvas, Size size, math.Random rnd) {
    final layers = <(double, double, double)>[
      // (相对高度, 浓度, 模糊sigma)
      (0.30, 0.055, 8),
      (0.22, 0.085, 3),
      (0.15, 0.120, 0),
    ];
    for (final (fh, alpha, sigma) in layers) {
      final baseY = size.height * 0.995;
      final h = size.height * fh;
      final path = _ridge(size.width, baseY, h, rnd);
      final paint = Paint()..color = _inkBase.withValues(alpha: alpha);
      if (sigma > 0) paint.maskFilter = MaskFilter.blur(BlurStyle.normal, sigma);
      canvas.drawPath(path, paint);
    }
  }

  Path _ridge(double w, double baseY, double h, math.Random rnd) {
    final p = Path()..moveTo(0, baseY);
    var y = baseY - h * (0.35 + rnd.nextDouble() * 0.4);
    p.lineTo(0, y);
    var x = 0.0;
    while (x < w) {
      final step = w * (0.10 + rnd.nextDouble() * 0.14);
      final nx = math.min(x + step, w);
      final ny = baseY - h * (0.14 + rnd.nextDouble() * 0.86);
      p.cubicTo(
        x + step * 0.35, y - h * 0.10 * rnd.nextDouble(),
        nx - step * 0.35, ny + h * 0.16 * rnd.nextDouble(),
        nx, ny,
      );
      x = nx;
      y = ny;
    }
    p.lineTo(w, baseY + h);
    p.lineTo(0, baseY + h);
    p.close();
    return p;
  }

  /// 一团不规则的墨（用极坐标加正弦扰动，比纯圆自然）。
  Path _blobPath(Offset c, double r, math.Random rnd) {
    const n = 16;
    final pts = <Offset>[];
    final phase = rnd.nextDouble() * math.pi * 2;
    for (var i = 0; i < n; i++) {
      final a = i / n * math.pi * 2;
      final wob = 1 + 0.22 * math.sin(a * 3 + phase) + 0.12 * math.sin(a * 5 - phase);
      pts.add(c + Offset(math.cos(a) * r * wob, math.sin(a) * r * wob * 0.78));
    }
    final p = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 0; i < n; i++) {
      final a = pts[i];
      final b = pts[(i + 1) % n];
      final mid = Offset((a.dx + b.dx) / 2, (a.dy + b.dy) / 2);
      p.quadraticBezierTo(a.dx, a.dy, mid.dx, mid.dy);
    }
    p.close();
    return p;
  }

  @override
  bool shouldRepaint(covariant _BackdropPainter old) =>
      old.seed != seed || old.mountains != mountains;
}

// ---------------------------------------------------------------- 墨晕

/// 一团墨晕：边缘不规则 + 高斯模糊。
///
/// 用径向渐变的圆看起来是"发光的球"，不是墨 —— 所以边缘必须扰动，
/// 再叠加模糊，才有纸上的洇开感。
class InkBlot extends StatelessWidget {
  const InkBlot({
    super.key,
    required this.size,
    this.color = _inkBase,
    this.alpha = 0.08,
    this.blur = 20,
    this.seed = 7,
    this.squash = 0.72,
  });

  final Size size;
  final Color color;
  final double alpha;
  final double blur;
  final int seed;

  /// 竖向压扁比例：墨在纸上洇开通常不是正圆
  final double squash;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: size,
          painter: _BlotPainter(
            color: color,
            alpha: alpha,
            blur: blur,
            seed: seed,
            squash: squash,
          ),
        ),
      ),
    );
  }
}

class _BlotPainter extends CustomPainter {
  _BlotPainter({
    required this.color,
    required this.alpha,
    required this.blur,
    required this.seed,
    required this.squash,
  });

  final Color color;
  final double alpha;
  final double blur;
  final int seed;
  final double squash;

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(seed);
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.shortestSide / 2;
    final path = _blob(c, r, rnd);
    canvas.drawPath(
      path,
      Paint()
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, blur)
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: alpha),
            color.withValues(alpha: alpha * 0.55),
            color.withValues(alpha: 0),
          ],
          stops: const [0.0, 0.5, 1.0],
        ).createShader(Rect.fromCircle(center: c, radius: r)),
    );
  }

  Path _blob(Offset c, double r, math.Random rnd) {
    const n = 14;
    final pts = <Offset>[];
    final phase = rnd.nextDouble() * math.pi * 2;
    for (var i = 0; i < n; i++) {
      final a = i / n * math.pi * 2;
      final wob = 1 + 0.20 * math.sin(a * 3 + phase) + 0.10 * math.sin(a * 5 - phase);
      pts.add(c + Offset(math.cos(a) * r * wob, math.sin(a) * r * wob * squash));
    }
    final p = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 0; i < n; i++) {
      final a = pts[i];
      final b = pts[(i + 1) % n];
      final mid = Offset((a.dx + b.dx) / 2, (a.dy + b.dy) / 2);
      p.quadraticBezierTo(a.dx, a.dy, mid.dx, mid.dy);
    }
    return p..close();
  }

  @override
  bool shouldRepaint(covariant _BlotPainter old) =>
      old.alpha != alpha || old.blur != blur || old.seed != seed;
}

// ---------------------------------------------------------------- 印章

/// 朱文印：粗边、竖排两字、边缘带崩口。落款用。
class InkSeal extends StatelessWidget {
  const InkSeal({
    super.key,
    this.text = '灯下',
    this.size = 58,
    this.opacity = 0.92,
  });

  final String text;
  final double size;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: RepaintBoundary(
        // 手工盖的印不会是水平的，转一点点就"活"了
        child: Transform.rotate(
          angle: -0.022,
          child: CustomPaint(
            size: Size(size, size),
            painter: _SealPainter(text: text, opacity: opacity),
          ),
        ),
      ),
    );
  }
}

class _SealPainter extends CustomPainter {
  _SealPainter({required this.text, required this.opacity});

  final String text;
  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(text.hashCode & 0x7fffffff);
    final inset = size.width * 0.06;
    final rect = Rect.fromLTWH(inset, inset, size.width - inset * 2, size.height - inset * 2);

    // 边框：分成小段画，每段端点抖一点 —— 印章的边从来不是直的
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width * 0.055
      ..strokeCap = StrokeCap.round
      ..color = T.accent.withValues(alpha: opacity);
    canvas.drawPath(_roughRect(rect, rnd, 1.1), border);

    // 印面：极淡的朱砂底，让字"陷"进去
    canvas.drawRect(rect.deflate(size.width * 0.045),
        Paint()..color = T.accent.withValues(alpha: opacity * 0.10));

    // 字：竖排，四周留出印边，不能顶到框上
    final fs = size.width * (text.length > 2 ? 0.26 : 0.34);
    final tp = TextPainter(
      text: TextSpan(
        text: text.split('').join('\n'),
        style: TextStyle(
          fontFamily: 'MaShanZheng',
          fontFamilyFallback: const ['KaiTi', '楷体', 'SimSun'],
          fontSize: fs,
          height: 1.12,
          color: T.accent.withValues(alpha: opacity),
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    )..layout(maxWidth: rect.width);
    tp.paint(
      canvas,
      Offset(rect.center.dx - tp.width / 2, rect.center.dy - tp.height / 2),
    );

    // 崩口：几个纸白小点，模拟印泥没吃透
    final chip = Paint()..color = const Color(0xFFFFFDF8).withValues(alpha: 0.85);
    for (var i = 0; i < 9; i++) {
      final t = rnd.nextDouble();
      final x = rect.left + t * rect.width;
      final side = rnd.nextBool() ? rect.top : rect.bottom;
      canvas.drawCircle(
        Offset(x, side + (rnd.nextDouble() - 0.5) * size.width * 0.05),
        size.width * (0.008 + rnd.nextDouble() * 0.016),
        chip,
      );
    }
  }

  Path _roughRect(Rect r, math.Random rnd, double amp) {
    final p = Path();
    final corners = [
      r.topLeft, r.topRight, r.bottomRight, r.bottomLeft,
    ];
    for (var s = 0; s < 4; s++) {
      final a = corners[s];
      final b = corners[(s + 1) % 4];
      const seg = 5;
      for (var i = 0; i <= seg; i++) {
        final t = i / seg;
        final x = a.dx + (b.dx - a.dx) * t + (rnd.nextDouble() - 0.5) * amp;
        final y = a.dy + (b.dy - a.dy) * t + (rnd.nextDouble() - 0.5) * amp;
        if (s == 0 && i == 0) {
          p.moveTo(x, y);
        } else {
          p.lineTo(x, y);
        }
      }
    }
    p.close();
    return p;
  }

  @override
  bool shouldRepaint(covariant _SealPainter old) =>
      old.text != text || old.opacity != opacity;
}

// ---------------------------------------------------------------- 竖排

/// 竖排小字：落款、题跋。逐字换行，行距按字号给。
class VerticalText extends StatelessWidget {
  const VerticalText(
    this.text, {
    super.key,
    this.size = 10,
    this.color,
    this.gap = 2,
  });

  final String text;
  final double size;
  final Color? color;
  final double gap;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final ch in text.split(''))
          Padding(
            padding: EdgeInsets.only(bottom: gap),
            child: Text(
              ch,
              style: TextStyle(
                fontFamily: 'MaShanZheng',
                fontFamilyFallback: const ['KaiTi', '楷体', 'SimSun'],
                fontSize: size,
                height: 1.0,
                color: color ?? T.textFaint,
              ),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------- 飞白

/// 一道"飞白"：两头虚、中间实，笔画里带干笔的断口。
class DryBrushLine extends StatelessWidget {
  const DryBrushLine({
    super.key,
    this.width = 120,
    this.height = 6,
    this.color,
    this.seed = 31,
  });

  final double width;
  final double height;
  final Color? color;
  final int seed;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: CustomPaint(
        size: Size(width, height),
        painter: _DryBrushPainter(color: color ?? T.accent, seed: seed),
      ),
    );
  }
}

class _DryBrushPainter extends CustomPainter {
  _DryBrushPainter({required this.color, required this.seed});

  final Color color;
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(seed);
    final h = size.height;
    final w = size.width;
    final mid = h * 0.5;

    // 厚度曲线：起笔就顿下去，中段最厚，过 60% 迅速收细，末端出锋。
    // 用 sin 的幂次控制"变细有多晚"，指数越小收得越晚、锋越长。
    double thick(double t) {
      final s = math.sin(math.pi * math.pow(t.clamp(0.0, 1.0), 0.62));
      return h * (0.10 + 0.40 * s);
    }

    double spine(double t) => mid + math.sin(t * math.pi * 1.25 + seed) * h * 0.05;

    final top = <Offset>[];
    final bot = <Offset>[];
    const steps = 40;
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      top.add(Offset(t * w, spine(t) - thick(t)));
      bot.add(Offset(t * w, spine(t) + thick(t)));
    }
    final body = Path()..moveTo(top.first.dx, top.first.dy);
    for (final p in top.skip(1)) {
      body.lineTo(p.dx, p.dy);
    }
    for (final p in bot.reversed) {
      body.lineTo(p.dx, p.dy);
    }
    body.close();

    // 在一个独立图层里画，然后用 BlendMode.clear 刮出干笔的断口 ——
    // 直接叠白色会脏，clear 才是真正的"露纸"。
    canvas.saveLayer(Offset.zero & size, Paint());
    canvas.drawPath(
      body,
      Paint()
        ..shader = LinearGradient(
          colors: [
            color.withValues(alpha: 0.0),
            color.withValues(alpha: 0.92),
            color.withValues(alpha: 0.96),
            color.withValues(alpha: 0.72),
            color.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.06, 0.40, 0.84, 1.0],
        ).createShader(Rect.fromLTWH(0, 0, w, h)),
    );

    // 飞白只出现在后半段：墨多时笔迹是实的，快写干了才拉出丝。
    // 每道断口都要细（<1px），粗了就变成"白色虚线"。
    final eraser = Paint()..blendMode = BlendMode.clear;
    for (var i = 0; i < 16; i++) {
      final t = 0.46 + rnd.nextDouble() * 0.50;
      final x = t * w;
      final len = w * (0.004 + rnd.nextDouble() * 0.016);
      final dy = (rnd.nextDouble() - 0.5) * h * 0.62;
      eraser.strokeWidth = 0.5 + rnd.nextDouble() * 0.6;
      canvas.drawLine(Offset(x, mid + dy), Offset(x + len, mid + dy), eraser);
    }
    canvas.restore();

    // 飞白丝：笔锋甩出去、已经离开纸面的几根细墨
    final hair = Paint()
      ..strokeWidth = 0.7
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 5; i++) {
      final t = 0.62 + rnd.nextDouble() * 0.36;
      hair.color = color.withValues(alpha: 0.12 + rnd.nextDouble() * 0.22);
      final y = mid + (rnd.nextDouble() - 0.5) * h * 0.9;
      canvas.drawLine(Offset(t * w, y), Offset(t * w + w * 0.035, y), hair);
    }
  }

  @override
  bool shouldRepaint(covariant _DryBrushPainter old) =>
      old.color != color || old.seed != seed;
}

// ---------------------------------------------------------------- 干支

/// 干支纪年（用于落款）。
String ganZhiYear(DateTime t) {
  const stems = ['甲', '乙', '丙', '丁', '戊', '己', '庚', '辛', '壬', '癸'];
  const branches = ['子', '丑', '寅', '卯', '辰', '巳', '午', '未', '申', '酉', '戌', '亥'];
  final n = (t.year - 4) % 60;
  return '${stems[n % 10]}${branches[n % 12]}';
}

/// 季节雅称，落款用。按**公历**季划分（3–5 春 / 6–8 夏 / 9–11 秋 / 12–2 冬），
/// 每季三个月各给一个成语化的说法。
/// 不用「仲秋」：那是农历八月的专名（中秋所在），拿来指十月就是错的。
String seasonWord(DateTime t) {
  const table = [
    ['初春', '仲春', '暮春'],
    ['初夏', '盛夏', '暮夏'],
    ['初秋', '深秋', '暮秋'],
    ['初冬', '寒冬', '暮冬'],
  ];
  final season = ((t.month + 9) % 12) ~/ 3;       // 3,4,5 → 0；12,1,2 → 3
  return table[season][t.month % 3];              // 3→0 4→1 5→2
}
