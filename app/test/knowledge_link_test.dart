// 知识库软链接的渲染契约。
//
// 这套超链接靠 `MdText` 里的 `[[...]]` 芯片实现，两个行为必须成立：
//   1) `[[k004#角色卡]]` 显示的是 `#` 后面的标题，不是 id；
//   2) 点击时回调收到的是**完整 target**（含 `#`），由调用方解析。
// 只要有一条不成立，知识库里点链接要么显示成乱码 id，要么跳不过去。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/widgets/md_text.dart';

Widget _wrap(String text, void Function(String) onLink) => MaterialApp(
      home: Scaffold(body: MdText(text, onLink: onLink)),
    );

void main() {
  testWidgets('带 # 标题的链接显示标题', (tester) async {
    await tester.pumpWidget(_wrap('见 [[k004#角色卡库]] 一节', (_) {}));
    expect(find.text('角色卡库'), findsOneWidget);
    expect(find.text('k004#角色卡库'), findsNothing);
  });

  testWidgets('点击回调拿到完整 target', (tester) async {
    String? got;
    await tester.pumpWidget(_wrap('见 [[k004#角色卡库]]', (t) => got = t));
    await tester.tap(find.text('角色卡库'));
    await tester.pump();
    expect(got, 'k004#角色卡库');
  });

  testWidgets('没有 onLink 时退化成普通文字，显示的也是标题', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: MdText('见 [[k004#角色卡库]]')),
    ));
    // RichText 里是一整段拼起来的 span，find.text 要求整体相等，
    // 这里要用 textContaining 做子串匹配。
    expect(find.textContaining('角色卡库', findRichText: true), findsOneWidget);
    expect(find.textContaining('k004#', findRichText: true), findsNothing);
  });

  testWidgets('裸 id 链接也能点', (tester) async {
    String? got;
    await tester.pumpWidget(_wrap('见 [[k009]]', (t) => got = t));
    await tester.tap(find.text('k009'));
    await tester.pump();
    expect(got, 'k009');
  });
}
