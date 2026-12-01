/// Mermaid 解析：只做"够画出来"的那一部分，认不出的语法一律返回 null。
///
/// 支持的图类型：
///   graph / flowchart  流程图、关系图（主力）
///   sequenceDiagram    时序图
///   classDiagram       类图（转成流程图画，够看关系）
///   pie                饼图
///
/// 不支持（故意）：gantt、state、ER、gitGraph —— 与其画得像，不如老实退回代码块。
library;

enum MermaidKind { flow, sequence, klass, pie }

enum MNodeShape { rect, round, diamond }

class MNode {
  MNode(this.id, {this.label = '', this.shape = MNodeShape.rect});

  final String id;
  String label;
  MNodeShape shape;

  /// `<br/>` 拆出来的多行：长标签硬塞一行会互相压住
  List<String> get lines => splitLabel(label);

  String get text => label.isEmpty ? id : label;
}

class MEdge {
  MEdge(this.from, this.to, {this.label = '', this.dashed = false});

  final String from;
  final String to;
  final String label;
  final bool dashed;
}

class MermaidGraph {
  MermaidGraph({
    required this.kind,
    this.leftToRight = true,
    this.nodes = const [],
    this.edges = const [],
    this.title = '',
    this.slices = const [],
    this.messages = const [],
    this.participants = const [],
  });

  final MermaidKind kind;
  final bool leftToRight;
  final List<MNode> nodes;
  final List<MEdge> edges;

  /// 饼图标题
  final String title;

  /// 饼图切片
  final List<MermaidSlice> slices;

  /// 时序图消息
  final List<MermaidMessage> messages;

  /// 时序图参与者（按出现顺序）
  final List<String> participants;
}

class MermaidSlice {
  MermaidSlice(this.label, this.value);

  final String label;
  final double value;
}

class MermaidMessage {
  MermaidMessage(this.from, this.to, this.text, {this.dashed = false, this.note = false});

  final String from;
  final String to;
  final String text;
  final bool dashed;

  /// Note over X: 这种，画成便签而不是箭头
  final bool note;
}

/// 标签里的 `<br/>` / `<br>` 换行；顺手把 \\n 也当换行
List<String> splitLabel(String raw) {
  final t = raw
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll('\\n', '\n');
  return t.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
}

const _edgeArrow = r'-->|==>|-.->|<\|--|\*--|o--|--\*|--o|--';

/// 解析入口：按首行分派。
MermaidGraph? parseMermaid(String src) {
  final lines = src
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((e) => e.trim())
      .toList();
  final body = lines.where((e) => e.isNotEmpty && !e.startsWith('%%')).toList();
  if (body.isEmpty) return null;
  final head = body.first.toLowerCase().replaceAll(' ', '');

  if (head.startsWith('graph') || head.startsWith('flowchart')) {
    return _parseFlow(body);
  }
  if (head.startsWith('sequencediagram')) return _parseSequence(body);
  if (head.startsWith('classdiagram')) return _parseClass(body);
  if (head.startsWith('pie')) return _parsePie(body);
  return null;
}

// ---------------------------------------------------------------- 流程图

MermaidGraph? _parseFlow(List<String> lines) {
  final head = lines.first.toLowerCase().replaceAll(' ', '');
  final leftToRight = !head.endsWith('tb') && !head.endsWith('td');

  final nodes = <String, MNode>{};
  final edges = <MEdge>[];
  final arrow = RegExp('($_edgeArrow)');

  MNode touch(String token) {
    var id = token.trim();
    var shape = MNodeShape.rect;
    var label = '';
    for (final pair in [
      ['[', ']', MNodeShape.rect],
      ['(', ')', MNodeShape.round],
      ['{', '}', MNodeShape.diamond],
    ]) {
      final open = pair[0] as String, close = pair[1] as String;
      final at = id.indexOf(open);
      if (at > 0 && id.endsWith(close)) {
        label = id.substring(at + 1, id.length - 1).trim();
        if (label.length >= 2 && label.startsWith('"') && label.endsWith('"')) {
          label = label.substring(1, label.length - 1);
        }
        shape = pair[2] as MNodeShape;
        id = id.substring(0, at).trim();
        break;
      }
    }
    if (id.isEmpty) id = label;
    final n = nodes.putIfAbsent(id, () => MNode(id));
    if (label.isNotEmpty) n.label = label;
    if (label.isNotEmpty) n.shape = shape;
    return n;
  }

  for (final line in lines.skip(1)) {
    if (RegExp(r'^(style|classDef|class|linkStyle|subgraph|end)\b').hasMatch(line)) {
      continue;
    }
    if (!arrow.hasMatch(line)) {
      if (RegExp(r'^[^\s\[\]\(\)\{\}]+[\[\(\{]').hasMatch(line)) touch(line);
      continue;
    }
    // 逐个箭头走：必须记住是哪种箭头，`-.->` 要画虚线。
    // （直接 split 会把箭头本身丢掉，全变成实线。）
    final hits = arrow.allMatches(line).toList();
    if (hits.isEmpty) continue;
    String? prev;
    var cursor = 0;
    for (var i = 0; i <= hits.length; i++) {
      final cut = i < hits.length ? hits[i].start : line.length;
      var seg = line.substring(cursor, cut).trim();
      // 这一段在**前一个箭头**之后：连线类型要用 hits[i-1]，用 hits[i] 会整体错位一格
      final arrowText = i > 0 ? hits[i - 1].group(0)! : '';
      cursor = i < hits.length ? hits[i].end : line.length;

      var label = '';
      if (seg.startsWith('|')) {
        final end = seg.indexOf('|', 1);
        if (end > 0) {
          label = seg.substring(1, end).trim();
          seg = seg.substring(end + 1).trim();
        }
      }
      if (seg.isEmpty) continue;
      final node = touch(seg);
      if (prev != null) {
        // 虚线只有 `-.->`；`-->` 也以 - 开头，不能拿首字符判断
        edges.add(MEdge(prev, node.id,
            label: label, dashed: arrowText.contains('.')));
      }
      prev = node.id;
    }
  }
  if (nodes.isEmpty) return null;
  return MermaidGraph(
    kind: MermaidKind.flow,
    leftToRight: leftToRight,
    nodes: nodes.values.toList(),
    edges: edges,
  );
}

// ---------------------------------------------------------------- 类图
//
// 类图最终也画成流程图：类名当节点，关系当边。方法体里的细节不画 ——
// 知识库里要的是"谁跟谁有关系"，不是 UML 全貌。

MermaidGraph? _parseClass(List<String> lines) {
  final nodes = <String, MNode>{};
  final edges = <MEdge>[];
  // 注意：Dart 的 \w 只认 [A-Za-z0-9_]，中文类名会被整行丢掉 —— 用"不含分隔符"来抓
  final name = r'([^\s<>|*o\-]+)';
  final rel = RegExp('^$name\\s*(<\\|--|\\*--|o--|-->|--)\\s*$name(?:\\s*:\\s*(.*))?\$');

  for (final line in lines.skip(1)) {
    if (line.startsWith('class ')) {
      final m = RegExp(r'^class\s+([^\s{<]+)').firstMatch(line);
      if (m != null) {
        nodes.putIfAbsent(m.group(1)!, () => MNode(m.group(1)!, label: m.group(1)!));
      }
      continue;
    }
    if (line == '}' || line.contains('{')) continue; // 成员块不画
    final m = rel.firstMatch(line);
    if (m == null) continue;
    final a = m.group(1)!, b = m.group(3)!;
    nodes.putIfAbsent(a, () => MNode(a, label: a));
    nodes.putIfAbsent(b, () => MNode(b, label: b));
    edges.add(MEdge(a, b,
        label: (m.group(4) ?? '').trim(), dashed: m.group(2) == '-->'));
  }
  if (nodes.isEmpty) return null;
  return MermaidGraph(
    kind: MermaidKind.klass,
    leftToRight: false,
    nodes: nodes.values.toList(),
    edges: edges,
  );
}

// ---------------------------------------------------------------- 时序图

MermaidGraph? _parseSequence(List<String> lines) {
  final participants = <String>[];
  final alias = <String, String>{};
  final messages = <MermaidMessage>[];

  void see(String id) {
    if (!participants.contains(id)) participants.add(id);
  }

  for (final line in lines.skip(1)) {
    if (line.startsWith('participant ') || line.startsWith('actor ')) {
      final m = RegExp(r'^(?:participant|actor)\s+(\w+)(?:\s+as\s+(.+))?$').firstMatch(line);
      if (m != null) {
        final id = m.group(1)!;
        see(id);
        if (m.group(2) != null) alias[id] = m.group(2)!.trim();
      }
      continue;
    }
    if (line.startsWith('Note ')) {
      final m = RegExp(r'^Note\s+(?:over|left of|right of)\s+([\w,\s]+?)\s*:\s*(.*)$')
          .firstMatch(line);
      if (m != null) {
        final who = m.group(1)!.split(',').first.trim();
        see(who);
        messages.add(MermaidMessage(who, who, m.group(2)!.trim(), note: true));
      }
      continue;
    }
    // A->>B: 文案 / A-->>B: 文案
    final m = RegExp(r'^(\w+)\s*(-->>|->>|-->|->|--x|-x)\s*(\w+)\s*:\s*(.*)$').firstMatch(line);
    if (m != null) {
      see(m.group(1)!);
      see(m.group(3)!);
      messages.add(MermaidMessage(
        m.group(1)!,
        m.group(3)!,
        m.group(4)!.trim(),
        dashed: m.group(2)!.startsWith('--'),
      ));
    }
  }
  if (messages.isEmpty) return null;
  return MermaidGraph(
    kind: MermaidKind.sequence,
    participants: participants,
    messages: messages,
  );
}

// ---------------------------------------------------------------- 饼图

MermaidGraph? _parsePie(List<String> lines) {
  var title = '';
  final slices = <MermaidSlice>[];
  // `pie title 篇幅分配` 标题就在首行；也可能另起一行写 title
  final inline = RegExp(r'^pie\s+title\s+(.+)$', caseSensitive: false)
      .firstMatch(lines.first);
  if (inline != null) title = inline.group(1)!.trim();

  for (final line in lines.skip(1)) {
    if (line.toLowerCase().startsWith('title ')) {
      title = line.substring(6).trim();
      continue;
    }
    final m = RegExp(r'^"?(.+?)"?\s*:\s*([\d.]+)$').firstMatch(line);
    if (m != null) {
      final v = double.tryParse(m.group(2)!);
      if (v != null && v > 0) slices.add(MermaidSlice(m.group(1)!.trim(), v));
    }
  }
  if (slices.isEmpty) return null;
  return MermaidGraph(kind: MermaidKind.pie, title: title, slices: slices);
}
