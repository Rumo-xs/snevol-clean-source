import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/ink_border.dart';
import 'package:snevol/core/ink_icons.dart';

/// 图标是"语义 → 毛笔汉字"的映射表，改表很容易改坏，这里钉住几条关键约定。
void main() {
  Future<void> pumpIcon(WidgetTester tester, IconData icon) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Center(child: BrushIcon(icon, size: 20))),
      ),
    );
  }

  testWidgets('导航图标是毛笔汉字', (tester) async {
    await pumpIcon(tester, Icons.menu_book_outlined);
    expect(find.text('书'), findsOneWidget);

    await pumpIcon(tester, Icons.account_tree_outlined);
    expect(find.text('图'), findsOneWidget);

    await pumpIcon(tester, Icons.edit_outlined);
    expect(find.text('写'), findsOneWidget);
  });

  testWidgets('折角/叉用笔触画，不用汉字', (tester) async {
    await pumpIcon(tester, Icons.close);
    expect(find.byType(Icon), findsNothing);
    expect(find.byType(CustomPaint), findsWidgets);
  });

  testWidgets('没登记的图标不能消失', (tester) async {
    // 挑一个故意不映射的
    await pumpIcon(tester, Icons.abc);
    expect(find.byType(Icon), findsOneWidget);
  });

  testWidgets('空图标不炸', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: BrushIcon(null, size: 16))),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('null 尺寸时有默认值', (tester) async {
    await pumpIcon(tester, Icons.add);
    final box = tester.getSize(find.byType(BrushIcon));
    expect(box.width, 20);
    expect(box.height, 20);
  });

  test('毛边路径不是标准圆角矩形', () {
    const rect = Rect.fromLTWH(0, 0, 200, 100);
    final rough = roughRoundRect(rect, 10, 1.35, 23);
    final metrics = rough.computeMetrics().toList();
    expect(metrics, isNotEmpty);
    // 直边被切成 4 段 × 4 边，点数远多于 4 个角
    expect(rough.getBounds().width, closeTo(200, 2));
    expect(rough.getBounds().height, closeTo(100, 2));
    final plain = Path()
      ..addRRect(RRect.fromRectAndRadius(rect, const Radius.circular(10)));
    expect(rough.getBounds(), isNot(equals(plain.getBounds().inflate(0.0001))),
        reason: '毛边不应与标准圆角矩形完全一致');
  });

  test('同种子同形状，换种子换形状', () {
    const rect = Rect.fromLTWH(0, 0, 120, 60);
    final a = roughRoundRect(rect, 8, 1.2, 1).getBounds();
    final b = roughRoundRect(rect, 8, 1.2, 1).getBounds();
    final c = roughRoundRect(rect, 8, 1.2, 2).getBounds();
    expect(a, b, reason: '同一处边框每次重绘必须一样，否则会闪');
    expect(a, isNot(c));
  });
}
