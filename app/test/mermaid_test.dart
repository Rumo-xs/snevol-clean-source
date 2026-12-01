import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/widgets/md_text.dart';
import 'package:snevol/widgets/mermaid_chart.dart';
import 'package:snevol/widgets/mermaid_parse.dart';

void main() {
  group('mermaid 解析', () {
    test('graph LR：节点、边、边上的标注', () {
      final g = parseMermaid('''
graph LR
  A[苏芷] -->|下药| B(苏听澜)
  B --> C{察觉?}
''');
      expect(g, isNotNull);
      expect(g!.leftToRight, isTrue);
      expect(g.nodes.map((n) => n.id).toSet(), {'A', 'B', 'C'});
      expect(g.nodes.firstWhere((n) => n.id == 'A').label, '苏芷');
      expect(g.nodes.firstWhere((n) => n.id == 'C').shape, MNodeShape.diamond);
      expect(g.edges.length, 2);
      expect(g.edges.first.label, '下药');
    });

    test('flowchart TB 是纵向', () {
      final g = parseMermaid('flowchart TB\n A --> B');
      expect(g!.leftToRight, isFalse);
    });

    test('链式写法拆成多段', () {
      final g = parseMermaid('graph LR\n A --> B --> C');
      expect(g!.edges.length, 2);
      expect(g.edges[0].to, 'B');
      expect(g.edges[1].from, 'B');
    });

    test('认不出的语法返回 null（不当图表硬画）', () {
      expect(parseMermaid('gantt\n title 排期'), isNull);
      expect(parseMermaid('随便一段话'), isNull);
    });

    test('忽略 style / classDef 这类行', () {
      final g = parseMermaid('graph LR\n A --> B\n style A fill:#fff\n classDef x fill:#000');
      expect(g!.nodes.length, 2);
      expect(g.edges.length, 1);
    });
  });

  group('其它图类型', () {
    test('时序图：参与者、消息、便签', () {
      final g = parseMermaid('''
sequenceDiagram
  participant A as 林知夏
  participant B as 陈屿
  A->>B: 术前谈话
  B-->>A: 我不同意
  Note over A: 她停了三秒
''');
      expect(g!.kind, MermaidKind.sequence);
      expect(g.participants, ['A', 'B']);
      expect(g.messages.length, 3);
      expect(g.messages.first.text, '术前谈话');
      expect(g.messages.last.note, isTrue);
    });

    test('类图：类名和关系转成图', () {
      final g = parseMermaid('''
classDiagram
  class 医生
  class 病人
  医生 <|-- 主治
  主治 --> 病人
''');
      expect(g!.kind, MermaidKind.klass);
      expect(g.nodes.map((n) => n.id), containsAll(['医生', '病人', '主治']));
      expect(g.edges.length, 2);
    });

    test('饼图：切片与占比', () {
      final g = parseMermaid('''
pie title 篇幅分配
  "主线" : 60
  "支线" : 30
  "留白" : 10
''');
      expect(g!.kind, MermaidKind.pie);
      expect(g.slices.length, 3);
      expect(g.title, '篇幅分配');
      expect(g.slices.first.value, 60);
    });

    test('仍不支持的类型返回 null（甘特/状态图）', () {
      expect(parseMermaid('gantt\n title A'), isNull);
      expect(parseMermaid('stateDiagram-v2\n A --> B'), isNull);
    });

    test('<br/> 拆成多行，不再当字面量', () {
      final g = parseMermaid('graph LR\n A[周砚<br/>副院长] --> B[陈屿]');
      final a = g!.nodes.firstWhere((n) => n.id == 'A');
      expect(a.lines, ['周砚', '副院长']);
    });
  });

  group('真实资料（春深 k006）', () {
    const source = '''flowchart TB
  LZY[林知夏<br/>心外科医生·主治]
  CY[陈屿<br/>建筑设计师·病人]
  LZY -->|主治·重逢| CY
  CY -->|高中恋人·八年| LZY
  ZY[周砚<br/>副院长之子·前未婚夫]
  ZY -->|要求转院| CY
  ZY -.->|其父卷入| QM[调解书第三条签名]
  SYL[三床老爷子<br/>老病人]
  SYL -->|病友·劝活| CY
  LZY -.->|收进内袋·未提起| BQ[图纸便签<br/>你不来我就当违约]
''';

    test('节点、边、虚线与多行标签都对', () {
      final g = parseMermaid(source)!;
      expect(g.leftToRight, isFalse, reason: 'TB 是纵向');
      expect(g.nodes.map((n) => n.id), containsAll(['LZY', 'CY', 'ZY', 'QM', 'SYL', 'BQ']));
      expect(g.edges.length, 6);
      // 虚线两条：ZY -.-> QM、LZY -.-> BQ
      expect(g.edges.where((e) => e.dashed).length, 2);
      final lzy = g.nodes.firstWhere((n) => n.id == 'LZY');
      expect(lzy.lines.length, 2, reason: '<br/> 要拆行');
      expect(lzy.lines.first, '林知夏');
    });
  });

  group('Markdown 里的集成', () {
    testWidgets('```mermaid 代码块画成图，不是代码', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 600,
            child: MdText('```mermaid\ngraph LR\n A[甲] --> B[乙]\n```'),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byType(MermaidChart), findsOneWidget);
      expect(find.textContaining('graph LR'), findsNothing);
    });

    testWidgets('非 mermaid 代码块仍然是代码', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 600, child: MdText('```dart\nvoid main() {}\n```')),
        ),
      ));
      await tester.pump();
      expect(find.byType(MermaidChart), findsNothing);
      expect(find.textContaining('void main'), findsOneWidget);
    });

    testWidgets('[[k004]] 渲染成可点的软链接芯片', (tester) async {
      final tapped = <String>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 600,
            child: MdText('详见 [[k004]] 那一篇。', onLink: tapped.add),
          ),
        ),
      ));
      await tester.pump();
      expect(find.textContaining('知识库 · k004'), findsOneWidget);
      await tester.tap(find.textContaining('知识库 · k004'));
      expect(tapped, ['k004']);
    });

    testWidgets('正文软链接：[[ch012@原文]] 点开带锚文本', (tester) async {
      final tapped = <String>[];
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 600,
            child: MdText('看她 [[ch012@她推开那扇门]] 那句。', onLink: tapped.add),
          ),
        ),
      ));
      await tester.pump();
      expect(find.textContaining('正文 · ch012'), findsOneWidget);
      await tester.tap(find.textContaining('正文 · ch012'));
      expect(tapped, ['ch012@她推开那扇门']);
    });

    testWidgets('没有 onLink 时退化成普通文字，不误导', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: SizedBox(width: 600, child: MdText('见 [[k004]]'))),
      ));
      await tester.pump();
      expect(find.textContaining('知识库 · k004'), findsNothing);
      expect(find.textContaining('k004', findRichText: true), findsOneWidget);
    });
  });
}
