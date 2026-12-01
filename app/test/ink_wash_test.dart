import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/ink_wash.dart';

/// 水墨铺底是画出来的，必须能被"量"到 —— 靠肉眼截图会被别的窗口挡住。
Future<({double top, double middle, double bottom})> _bands(
  WidgetTester tester,
  Size size,
) async {
  final key = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      home: RepaintBoundary(
        key: key,
        child: SizedBox(
          width: size.width,
          height: size.height,
          child: const InkBackdrop(),
        ),
      ),
    ),
  );
  await tester.pump();

  final boundary =
      key.currentContext!.findRenderObject() as RenderRepaintBoundary;
  late Uint8List pixels;
  late int imageWidth;
  // toImage 要走真实光栅管线，必须放在 runAsync 里，否则测试会卡住
  await tester.runAsync(() async {
    final img = await boundary.toImage();
    imageWidth = img.width;
    final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    pixels = data!.buffer.asUint8List();
  });

  double meanY(double fromPct, double toPct) {
    final y0 = (size.height * fromPct).round();
    final y1 = (size.height * toPct).round();
    var sum = 0.0;
    var n = 0;
    for (var y = y0; y < y1; y++) {
      for (var x = 0; x < size.width.toInt(); x += 4) {
        final i = (y * imageWidth + x) * 4;
        sum += (pixels[i] + pixels[i + 1] + pixels[i + 2]) / 3;
        n++;
      }
    }
    return sum / n;
  }

  return (
    top: meanY(0.02, 0.12),
    middle: meanY(0.45, 0.55),
    bottom: meanY(0.88, 0.98),
  );
}

void main() {
  testWidgets('底部有远山：越靠下越暗', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 320));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final b = await _bands(tester, const Size(420, 320));
    expect(b.bottom, lessThan(b.middle - 1.5),
        reason: 'bottom=${b.bottom} middle=${b.middle}');
  });

  testWidgets('顶部有淡墨，但不会压到看不清字', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 320));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final b = await _bands(tester, const Size(420, 320));
    expect(b.top, lessThan(253), reason: 'top=${b.top} 应当比白纸暗一点');
    expect(b.top, greaterThan(225), reason: 'top=${b.top} 太黑会吃掉正文');
  });

  test('干支与季节雅称', () {
    expect(ganZhiYear(DateTime(2026, 10, 29)), '丙午');
    // 公历季：每月一档，季首"初"、季中"仲/盛/深/寒"、季末"暮"
    expect(seasonWord(DateTime(2026, 3, 1)), '初春');
    expect(seasonWord(DateTime(2026, 4, 1)), '仲春');
    expect(seasonWord(DateTime(2026, 5, 1)), '暮春');
    expect(seasonWord(DateTime(2026, 6, 15)), '初夏');
    expect(seasonWord(DateTime(2026, 7, 15)), '盛夏');
    expect(seasonWord(DateTime(2026, 10, 29)), '深秋');
    expect(seasonWord(DateTime(2026, 12, 20)), '初冬');
    expect(seasonWord(DateTime(2027, 2, 5)), '暮冬');
  });
}
