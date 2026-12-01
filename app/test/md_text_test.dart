import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/widgets/md_text.dart';

/// 会话结论里全是 Markdown，之前整段当纯文本吐出来，用户看到的是 `**xx**`。
void main() {
  Future<void> pump(WidgetTester tester, String md) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(width: 320, child: MdText(md)),
      ),
    ));
    await tester.pump();
  }

  test('块级解析：标题/列表/引用/代码/分隔线/段落', () {
    final blocks = parseMarkdownBlocks('''
# 大标题

这是第一段
第二行

- 甲
- 乙
1. 一
2. 二

> 引用一句

```
code here
```

---
''');
    final kinds = blocks.map((b) => b.kind).toList();
    expect(kinds, [
      MdBlockKind.heading,
      MdBlockKind.paragraph,
      MdBlockKind.bullet,
      MdBlockKind.bullet,
      MdBlockKind.ordered,
      MdBlockKind.ordered,
      MdBlockKind.quote,
      MdBlockKind.code,
      MdBlockKind.hr,
    ]);
    expect(blocks[0].level, 1);
    expect(blocks[1].text, '这是第一段\n第二行');
    expect(blocks[4].index, 1);
    expect(blocks[5].index, 2);
    expect(blocks[7].text, 'code here');
  });

  testWidgets('粗体不再显示星号', (tester) async {
    await pump(tester, '- **k001 人物设定**：补全两个主角');
    expect(find.textContaining('**', findRichText: true), findsNothing);
    expect(find.textContaining('k001 人物设定', findRichText: true), findsOneWidget);
  });

  testWidgets('列表每行一个块，不再挤成一坨', (tester) async {
    await pump(tester, '- 甲\n- 乙\n- 丙');
    expect(find.text('·'), findsNWidgets(3));
    expect(find.textContaining('甲', findRichText: true), findsOneWidget);
    expect(find.textContaining('丙', findRichText: true), findsOneWidget);
  });

  testWidgets('有序列表用序号', (tester) async {
    await pump(tester, '1. 先看设定\n2. 再动笔');
    expect(find.text('1.'), findsOneWidget);
    expect(find.text('2.'), findsOneWidget);
  });

  testWidgets('标题去掉井号', (tester) async {
    await pump(tester, '## 资料库');
    expect(find.textContaining('#', findRichText: true), findsNothing);
    expect(find.textContaining('资料库', findRichText: true), findsOneWidget);
  });

  testWidgets('行内代码去掉反引号', (tester) async {
    await pump(tester, '调用 `write_chapter` 写入');
    expect(find.textContaining('`', findRichText: true), findsNothing);
    expect(find.textContaining('write_chapter', findRichText: true), findsOneWidget);
  });

  testWidgets('链接只留文字', (tester) async {
    await pump(tester, '见 [文档](https://example.com/x) 一节');
    expect(find.textContaining('https://', findRichText: true), findsNothing);
    expect(find.textContaining('文档', findRichText: true), findsOneWidget);
  });

  testWidgets('空串不炸', (tester) async {
    await pump(tester, '');
    expect(tester.takeException(), isNull);
  });

  // 知识库导入的资料大量是表格。之前解析器明确"不认表格"，界面上就是一堆竖线。
  test('表格被切成一个块，表头在第一行', () {
    final blocks = parseMarkdownBlocks(
      '|章|标题|梗概|\n|---|---|---|\n|ch001|序章|挂出全书人物表|\n|ch002|赘婿|当场戳破陷阱|',
    );
    expect(blocks.length, 1);
    expect(blocks.first.kind, MdBlockKind.table);
    expect(blocks.first.rows.first, ['章', '标题', '梗概']);
    expect(blocks.first.rows.length, 3, reason: '表头 + 两行数据');
    expect(blocks.first.rows[1], ['ch001', '序章', '挂出全书人物表']);
  });

  test('表格前后的段落各自成块', () {
    final blocks = parseMarkdownBlocks(
      '开头的说明。\n\n|a|b|\n|---|---|\n|1|2|\n\n结尾的话。',
    );
    expect(blocks.map((b) => b.kind).toList(), [
      MdBlockKind.paragraph,
      MdBlockKind.table,
      MdBlockKind.paragraph,
    ]);
  });

  test('只有竖线没有分隔行，不当表格（是普通文字）', () {
    final blocks = parseMarkdownBlocks('| 这不是表格\n| 只是两行以竖线开头的字');
    expect(blocks.every((b) => b.kind != MdBlockKind.table), isTrue);
  });

  testWidgets('表格真的渲染成 Table，窄栏也不溢出', (tester) async {
    const src = '|章|标题|梗概|\n|---|---|---|\n'
        '|ch001|序章|挂出全书人物表与禁忌图谱，交代核心冲突与内容标签。|';
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(width: 520, child: MdText(src)),
      ),
    ));
    expect(find.byType(Table), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('挂出全书人物表', findRichText: true), findsOneWidget);
  });
}
