import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/widgets/page_header.dart';

void _noop() {}

/// 顶栏标题曾经是裸 `Text`：章节名一长就把右边的按钮挤出容器，
/// 界面上出现黄黑斜纹（RenderFlex overflow）。
/// 导入的电子书章节名经常是「第1章 战败，公主要去草原和亲」这种长度，
/// 所以这条必须钉住。
void main() {
  Widget host({required String title, double width = 420}) => MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: PageHeader(
              title: title,
              meta: '1234 字 · 自动保存',
              trailing: const [
                HeaderAction(
                    icon: Icons.fact_check_outlined, label: '审阅', onTap: _noop),
                HeaderAction(icon: Icons.history, label: '历史', onTap: _noop),
                HeaderAction(
                    icon: Icons.save_outlined, label: '保存', onTap: _noop),
              ],
            ),
          ),
        ),
      );

  testWidgets('超长章节名不撑破顶栏', (tester) async {
    await tester.pumpWidget(host(
      title: '第1章 战败，公主要去草原和亲，这一章的名字特别长特别长特别长',
    ));
    expect(tester.takeException(), isNull, reason: '不应该出现 RenderFlex 溢出');
    // 右边按钮仍然在画面里
    expect(find.text('审阅'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
  });

  testWidgets('标题过长时截断成一行，不换行', (tester) async {
    await tester.pumpWidget(host(
      title: '第1章 战败，公主要去草原和亲，这一章的名字特别长特别长特别长',
    ));
    final t = tester.widget<Text>(find.textContaining('第1章 战败'));
    expect(t.maxLines, 1);
    expect(t.overflow, TextOverflow.ellipsis);
  });

  testWidgets('短标题不被无谓截断', (tester) async {
    await tester.pumpWidget(host(title: '第1章 战败', width: 900));
    final t = tester.widget<Text>(find.text('第1章 战败'));
    expect(t.maxLines, 1);
    expect(tester.takeException(), isNull);
  });
}
