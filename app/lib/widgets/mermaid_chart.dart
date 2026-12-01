import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme.dart';
import 'mermaid_parse.dart';

/// Mermaid 图：自己解析、自己画。
///
/// **为什么不引 webview**：Windows 上依赖 WebView2 运行时，装没装不确定；
/// **为什么不调 mermaid-cli**：Node + puppeteer 几百 MB，只为画几张图太贵。
///
/// 画布交互（这一版重做）：
///   · **Ctrl + 滚轮** 缩放；**普通滚轮不拦**，仍然滚页面 ——
///     上一版交给 InteractiveViewer，结果上下翻页时图跟着放大缩小，等于劫持了页面滚动。
///   · 左键拖动 = 平移，双击 = 复位。
class MermaidChart extends StatelessWidget {
  const MermaidChart(this.source, {super.key, this.height = 300});

  final String source;
  final double height;

  @override
  Widget build(BuildContext context) {
    final graph = parseMermaid(source);
    if (graph == null) {
      // 认不出就当代码块，不装作画出来了
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(9),
        decoration: BoxDecoration(
          color: const Color(0x0F2A2723),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          source.trim(),
          style: const TextStyle(
            fontFamily: 'Consolas',
            fontFamilyFallback: ['Courier New', 'monospace'],
            fontSize: 11.5,
            height: 1.5,
          ),
        ),
      );
    }
    return _Canvas(graph: graph, height: height);
  }
}

class _Canvas extends StatefulWidget {
  const _Canvas({required this.graph, required this.height});

  final MermaidGraph graph;
  final double height;

  @override
  State<_Canvas> createState() => _CanvasState();
}

class _CanvasState extends State<_Canvas> {
  double _scale = 1;
  Offset _pan = Offset.zero;

  @override
  Widget build(BuildContext context) {
    final painter = _painterFor(widget.graph);
    final size = _measure(painter);
    final canvasW = math.max(size.width, 320.0);
    final canvasH = math.max(size.height, widget.height - 40);

    return Container(
      height: widget.height,
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: T.inkLineFaint),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Expanded(
            child: Listener(
              // 关键：只有 Ctrl 按住时才碰滚轮，否则一个字节都不消费，
              // 让事件冒泡给外层页面滚动
              onPointerSignal: (e) {
                if (e is! PointerScrollEvent) return;
                if (!HardwareKeyboard.instance.isControlPressed) return;
                GestureBinding.instance.pointerSignalResolver
                    .register(e, (event) {
                  final delta = (event as PointerScrollEvent).scrollDelta.dy;
                  final next =
                      (_scale * (delta > 0 ? 0.9 : 1.1)).clamp(0.4, 3.0);
                  if (next != _scale) setState(() => _scale = next);
                });
              },
              child: GestureDetector(
                onPanUpdate: (d) => setState(() => _pan += d.delta),
                onDoubleTap: () => setState(() {
                  _scale = 1;
                  _pan = Offset.zero;
                }),
                child: ClipRect(
                  child: OverflowBox(
                    alignment: Alignment.topLeft,
                    maxWidth: double.infinity,
                    maxHeight: double.infinity,
                    child: Transform.translate(
                      offset: _pan,
                      child: Transform.scale(
                        scale: _scale,
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          width: canvasW,
                          height: canvasH,
                          child: CustomPaint(painter: painter),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Container(
            height: 22,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            width: double.infinity,
            child: Row(
              children: [
                Text(_kindLabel(widget.graph.kind),
                    style: ui(9.5, color: T.textFaint)),
                const Spacer(),
                Text('Ctrl+滚轮缩放 · 拖动平移 · 双击复位',
                    style: ui(9, color: T.textFaint)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 每种图自己算尺寸：画布大小按内容来，不能让节点被切掉
  Size _measure(CustomPainter p) {
    if (p is _FlowPainter) return p.measure();
    if (p is _SeqPainter) return p.measure();
    if (p is _PiePainter) return p.measure();
    return const Size(320, 200);
  }

  static String _kindLabel(MermaidKind k) => switch (k) {
        MermaidKind.flow => 'flow',
        MermaidKind.klass => 'class',
        MermaidKind.sequence => 'sequence',
        MermaidKind.pie => 'pie',
      };

  static CustomPainter _painterFor(MermaidGraph g) => switch (g.kind) {
        MermaidKind.pie => _PiePainter(g),
        MermaidKind.sequence => _SeqPainter(g),
        _ => _FlowPainter(g),
      };
}

// ---------------------------------------------------------------- 调色
//
// 上一版全是白底灰边，一屏下来分不清哪层是哪层。按层级轮换三种主题色：
// 朱砂（主线）/ 石蓝（旁支）/ 苔绿（结果），都是低饱和浅底，不抢正文。
const _palette = [T.accent, T.blue, T.green];

Color _tint(Color c, double alpha) => c.withValues(alpha: alpha);

// ---------------------------------------------------------------- 流程图

class _FlowPainter extends CustomPainter {
  _FlowPainter(this.graph);

  final MermaidGraph graph;

  static const _pad = 20.0;
  static const _gap = 54.0;
  static const _sibling = 14.0;
  static const _maxNodeW = 190.0;

  late final List<_Placed> _placed = _layout();
  late final Size _size = _measure();

  Size measure() => _size;

  Size _measure() {
    var w = 0.0, h = 0.0;
    for (final p in _placed) {
      w = math.max(w, p.rect.right);
      h = math.max(h, p.rect.bottom);
    }
    return Size(w + _pad, h + _pad);
  }

  Size _nodeSize(MNode n) {
    final tp = TextPainter(
      text: TextSpan(text: n.lines.join('\n'), style: serif(11, color: T.text)),
      textDirection: TextDirection.ltr,
      maxLines: n.lines.length,
    )..layout(maxWidth: _maxNodeW - 20);
    return Size(math.max(tp.width + 24, 72), math.max(tp.height + 16, 34));
  }

  List<_Placed> _layout() {
    final byId = {for (final n in graph.nodes) n.id: n};
    final preds = <String, List<String>>{for (final n in graph.nodes) n.id: []};
    for (final e in graph.edges) {
      if (byId.containsKey(e.to) && byId.containsKey(e.from)) {
        preds[e.to]!.add(e.from);
      }
    }

    final level = <String, int>{};
    int levelOf(String id, Set<String> seen) {
      final got = level[id];
      if (got != null) return got;
      if (!seen.add(id)) return 0;
      var l = 0;
      for (final p in preds[id] ?? const <String>[]) {
        l = math.max(l, levelOf(p, seen) + 1);
      }
      level[id] = l;
      return l;
    }

    for (final n in graph.nodes) {
      levelOf(n.id, <String>{});
    }

    final order = {for (var i = 0; i < graph.nodes.length; i++) graph.nodes[i].id: i};
    final buckets = <int, List<MNode>>{};
    for (final n in graph.nodes) {
      buckets.putIfAbsent(level[n.id] ?? 0, () => []).add(n);
    }

    // 每层先量出来：层间按"最宽/最高"推进，长标签不会再压到下一层
    final sizes = <String, Size>{for (final n in graph.nodes) n.id: _nodeSize(n)};
    final levelKeys = buckets.keys.toList()..sort();
    final levelExtent = <int, double>{};
    for (final k in levelKeys) {
      var maxExtent = 0.0;
      for (final n in buckets[k]!) {
        final s = sizes[n.id]!;
        maxExtent = math.max(maxExtent, graph.leftToRight ? s.width : s.height);
      }
      levelExtent[k] = maxExtent;
    }

    final start = <int, double>{};
    var cursor = _pad;
    for (final k in levelKeys) {
      start[k] = cursor;
      cursor += levelExtent[k]! + _gap;
    }

    final out = <_Placed>[];
    final across = <int, double>{};
    for (final k in levelKeys) {
      buckets[k]!.sort((a, b) => (order[a.id] ?? 0).compareTo(order[b.id] ?? 0));
      for (final n in buckets[k]!) {
        final s = sizes[n.id]!;
        final at = across[k] ?? _pad;
        final rect = graph.leftToRight
            ? Rect.fromLTWH(start[k]!, at, s.width, s.height)
            : Rect.fromLTWH(at, start[k]!, s.width, s.height);
        out.add(_Placed(n, k, rect));
        across[k] = at + (graph.leftToRight ? s.height : s.width) + _sibling;
      }
    }
    return out;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final byId = {for (final p in _placed) p.node.id: p};

    for (final e in graph.edges) {
      final a = byId[e.from], b = byId[e.to];
      if (a == null || b == null) continue;
      final from = a.rect.center, to = b.rect.center;
      final dir = to - from;
      final len = dir.distance;
      if (len < 1) continue;
      final unit = dir / len;
      final start = from + unit * (a.rect.width * 0.42);
      final end = to - unit * (b.rect.width * 0.44);

      final paint = Paint()
        ..color = _tint(T.inkLine, 0.85)
        ..strokeWidth = 1.1
        ..style = PaintingStyle.stroke;
      if (e.dashed) {
        _dashed(canvas, start, end, paint);
      } else {
        canvas.drawLine(start, end, paint);
      }
      _arrowHead(canvas, end, unit);
      if (e.label.isNotEmpty) {
        _edgeLabel(canvas, e.label,
            Offset((start.dx + end.dx) / 2, (start.dy + end.dy) / 2));
      }
    }

    for (final p in _placed) {
      _node(canvas, p);
    }
  }

  void _dashed(Canvas canvas, Offset a, Offset b, Paint paint) {
    const dash = 5.0, gap = 4.0;
    final total = (b - a).distance;
    if (total < 1) return;
    final unit = (b - a) / total;
    var t = 0.0;
    while (t < total) {
      final e = math.min(t + dash, total);
      canvas.drawLine(a + unit * t, a + unit * e, paint);
      t = e + gap;
    }
  }

  void _arrowHead(Canvas canvas, Offset tip, Offset unit) {
    final back = -unit;
    final left = Offset(-unit.dy, unit.dx);
    final p1 = tip + back * 7 + left * 3.6;
    final p2 = tip + back * 7 - left * 3.6;
    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(p1.dx, p1.dy)
      ..lineTo(p2.dx, p2.dy)
      ..close();
    canvas.drawPath(path, Paint()..color = _tint(T.inkLine, 0.9));
  }

  /// 边标签：先铺一块纸色底，否则线穿过字看不清
  void _edgeLabel(Canvas canvas, String text, Offset at) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: ui(9, color: T.textDim)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: 140);
    final r = Rect.fromCenter(
        center: at.translate(0, -9), width: tp.width + 8, height: tp.height + 2);
    canvas.drawRRect(
      RRect.fromRectAndRadius(r, const Radius.circular(3)),
      Paint()..color = _tint(T.surface, 0.92),
    );
    tp.paint(canvas, Offset(r.left + 4, r.top + 1));
  }

  void _node(Canvas canvas, _Placed p) {
    final r = p.rect;
    final tone = _palette[p.level % _palette.length];

    if (p.node.shape == MNodeShape.diamond) {
      final path = Path()
        ..moveTo(r.center.dx, r.top)
        ..lineTo(r.right, r.center.dy)
        ..lineTo(r.center.dx, r.bottom)
        ..lineTo(r.left, r.center.dy)
        ..close();
      canvas.drawPath(path, Paint()..color = _tint(tone, 0.10));
      canvas.drawPath(
          path,
          Paint()
            ..color = _tint(tone, 0.6)
            ..strokeWidth = 1.1
            ..style = PaintingStyle.stroke);
    } else {
      final rr = RRect.fromRectAndRadius(
          r, Radius.circular(p.node.shape == MNodeShape.round ? 16 : 4));
      canvas.drawRRect(rr, Paint()..color = T.paper);
      // 左边一道色条：一眼看出它在第几层
      canvas.save();
      canvas.clipRRect(rr);
      canvas.drawRect(Rect.fromLTWH(r.left, r.top, 3.2, r.height),
          Paint()..color = _tint(tone, 0.8));
      canvas.restore();
      canvas.drawRRect(
          rr,
          Paint()
            ..color = _tint(tone, 0.45)
            ..strokeWidth = 1
            ..style = PaintingStyle.stroke);
    }

    final tp = TextPainter(
      text: TextSpan(
        text: p.node.lines.join('\n'),
        style: serif(11, color: T.text, height: 1.35),
      ),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
      maxLines: p.node.lines.length,
    )..layout(maxWidth: r.width - 16);
    tp.paint(canvas, r.center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant _FlowPainter old) => old.graph != graph;
}

class _Placed {
  _Placed(this.node, this.level, this.rect);

  final MNode node;
  final int level;
  final Rect rect;
}

// ---------------------------------------------------------------- 时序图

class _SeqPainter extends CustomPainter {
  _SeqPainter(this.graph);

  final MermaidGraph graph;

  static const _pad = 20.0;
  static const _laneW = 128.0;
  static const _headH = 34.0;
  static const _rowH = 34.0;

  Size measure() {
    final rows = graph.messages.length;
    return Size(
      _pad * 2 + graph.participants.length * _laneW + 20,
      _pad + _headH + 16 + rows * _rowH + _pad,
    );
  }

  double _laneX(int i) => _pad + i * _laneW + _laneW / 2;

  @override
  void paint(Canvas canvas, Size size) {
    final idx = {
      for (var i = 0; i < graph.participants.length; i++) graph.participants[i]: i
    };

    // 泳道竖线
    for (var i = 0; i < graph.participants.length; i++) {
      final x = _laneX(i);
      final paint = Paint()
        ..color = _tint(T.inkLine, 0.45)
        ..strokeWidth = 1;
      var y = _pad + _headH + 8;
      while (y < size.height - _pad) {
        canvas.drawLine(Offset(x, y), Offset(x, math.min(y + 5, size.height)), paint);
        y += 9;
      }
    }

    // 参与者
    for (var i = 0; i < graph.participants.length; i++) {
      final r = Rect.fromCenter(
          center: Offset(_laneX(i), _pad + _headH / 2),
          width: _laneW - 18,
          height: _headH);
      final tone = _palette[i % _palette.length];
      canvas.drawRRect(RRect.fromRectAndRadius(r, const Radius.circular(5)),
          Paint()..color = _tint(tone, 0.09));
      canvas.drawRRect(
          RRect.fromRectAndRadius(r, const Radius.circular(5)),
          Paint()
            ..color = _tint(tone, 0.5)
            ..strokeWidth = 1
            ..style = PaintingStyle.stroke);
      final tp = TextPainter(
        text: TextSpan(text: graph.participants[i], style: serif(11, color: T.text)),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: r.width - 12);
      tp.paint(canvas, r.center - Offset(tp.width / 2, tp.height / 2));
    }

    var y = _pad + _headH + 16 + _rowH / 2;
    var n = 0;
    for (final m in graph.messages) {
      n++;
      if (m.note) {
        final r = Rect.fromCenter(
            center: Offset(_laneX(idx[m.from] ?? 0), y),
            width: _laneW - 24,
            height: 22);
        canvas.drawRRect(RRect.fromRectAndRadius(r, const Radius.circular(3)),
            Paint()..color = _tint(T.accent, 0.10));
        final tp = TextPainter(
          text: TextSpan(text: m.text, style: ui(9.5, color: T.textDim)),
          textDirection: TextDirection.ltr,
          maxLines: 1,
          ellipsis: '…',
        )..layout(maxWidth: r.width - 10);
        tp.paint(canvas, r.center - Offset(tp.width / 2, tp.height / 2));
      } else {
        final a = _laneX(idx[m.from] ?? 0), b = _laneX(idx[m.to] ?? 0);
        final paint = Paint()
          ..color = _tint(T.inkLine, 0.9)
          ..strokeWidth = 1.1
          ..style = PaintingStyle.stroke;
        if (m.dashed) {
          const dash = 5.0, gap = 4.0;
          var t = math.min(a, b);
          final end = math.max(a, b);
          while (t < end) {
            canvas.drawLine(Offset(t, y), Offset(math.min(t + dash, end), y), paint);
            t += dash + gap;
          }
        } else {
          canvas.drawLine(Offset(a, y), Offset(b, y), paint);
        }
        _head(canvas, Offset(b, y), b >= a ? 1.0 : -1.0);

        final tp = TextPainter(
          text: TextSpan(text: '$n. ${m.text}', style: ui(9.5, color: T.textDim)),
          textDirection: TextDirection.ltr,
          maxLines: 1,
          ellipsis: '…',
        )..layout(maxWidth: math.max((b - a).abs() - 16, 110));
        final x = (a + b) / 2 - tp.width / 2;
        canvas.drawRect(Rect.fromLTWH(x - 3, y - 15, tp.width + 6, 13),
            Paint()..color = _tint(T.surface, 0.9));
        tp.paint(canvas, Offset(x, y - 15));
      }
      y += _rowH;
    }
  }

  void _head(Canvas canvas, Offset tip, double dir) {
    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(tip.dx - 7 * dir, tip.dy - 3.6)
      ..lineTo(tip.dx - 7 * dir, tip.dy + 3.6)
      ..close();
    canvas.drawPath(path, Paint()..color = _tint(T.inkLine, 0.9));
  }

  @override
  bool shouldRepaint(covariant _SeqPainter old) => old.graph != graph;
}

// ---------------------------------------------------------------- 饼图

class _PiePainter extends CustomPainter {
  _PiePainter(this.graph);

  final MermaidGraph graph;

  static const _legendW = 200.0;

  Size measure() => const Size(300 + _legendW + 40, 260);

  @override
  void paint(Canvas canvas, Size size) {
    final total = graph.slices.fold<double>(0, (a, s) => a + s.value);
    if (total <= 0) return;

    final r = math.min(size.height - 40, 220) / 2;
    final center = Offset(20 + r + 12, size.height / 2 + 6);
    var start = -math.pi / 2;

    for (var i = 0; i < graph.slices.length; i++) {
      final s = graph.slices[i];
      final sweep = s.value / total * math.pi * 2;
      final tone = _palette[i % _palette.length];
      canvas.drawArc(Rect.fromCircle(center: center, radius: r), start, sweep, true,
          Paint()..color = _tint(tone, 0.32));
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: r),
        start,
        sweep,
        true,
        Paint()
          ..color = _tint(tone, 0.8)
          ..strokeWidth = 1
          ..style = PaintingStyle.stroke,
      );
      start += sweep;
    }

    // 图例
    var y = size.height / 2 + 6 - graph.slices.length * 11;
    for (var i = 0; i < graph.slices.length; i++) {
      final s = graph.slices[i];
      final tone = _palette[i % _palette.length];
      canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTWH(center.dx + r + 30, y, 10, 10), const Radius.circular(2)),
        Paint()..color = _tint(tone, 0.5),
      );
      final pct = (s.value / total * 100).round();
      final tp = TextPainter(
        text:
            TextSpan(text: '${s.label}  $pct%', style: ui(10, color: T.textDim)),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: _legendW);
      tp.paint(canvas, Offset(center.dx + r + 46, y - 3));
      y += 22;
    }

    if (graph.title.isNotEmpty) {
      final tp = TextPainter(
        text: TextSpan(text: graph.title, style: serif(11, color: T.text)),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: size.width - 40);
      tp.paint(canvas, const Offset(20, 10));
    }
  }

  @override
  bool shouldRepaint(covariant _PiePainter old) => old.graph != graph;
}
