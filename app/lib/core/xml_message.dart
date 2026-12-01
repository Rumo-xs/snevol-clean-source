/// 把一条 Agent 消息拆成结构化的段。
///
/// 模型按约定输出：
/// ```xml
/// <answer>结论正文（Markdown）</answer>
/// <artifacts>
/// k016 四条主线 · 断点诊断
/// ch454
/// </artifacts>
/// ```
///
/// **容错是硬要求**（这里不是"顺手加的"）：
/// - 流式中途标签是半截的（`<ans`），不能把半截标签当正文吐出来
/// - 老会话里全是无标签纯文本，得整条当一个 answer
/// - 模型偶尔只写开头不写结尾（`<answer>…` 没有闭合），要把剩下的都当 answer
library;

/// 段类型。
enum MsgPartKind { answer, artifacts, thinking, text }

class MsgPart {
  const MsgPart(this.kind, this.body);

  final MsgPartKind kind;
  final String body;

  @override
  String toString() => 'MsgPart($kind, ${body.length}字)';
}

/// 已知标签 → 段类型。只认这三个：模型多写标签只会更乱。
const _tags = {
  'answer': MsgPartKind.answer,
  'artifacts': MsgPartKind.artifacts,
  'thinking': MsgPartKind.thinking,
};

/// 拆段。**没有标签就返回一个 answer 段**（老消息、模型偷懒都走这条路）。
List<MsgPart> splitXmlMessage(String text) {
  final src = text.trim();
  if (src.isEmpty) return const [];

  // 完全没有已知标签：整条当结论。这也顺手挡掉了「模型把工具调用写成
  // <||DSML||…>」那类脏数据 —— 它不含这些标签，会原样成为正文，
  // 由调用方那边的 stripToolMarkup 再过滤一层。
  if (!_hasAnyTag(src)) return [MsgPart(MsgPartKind.answer, src)];

  final out = <MsgPart>[];
  final lower = src.toLowerCase();
  var cursor = 0;

  while (cursor < src.length) {
    final open = _nextOpen(lower, cursor);
    if (open == null) {
      // 剩下的没有标签了：当成上一段的续写（或单独的正文段）
      final rest = src.substring(cursor).trim();
      if (rest.isNotEmpty) {
        final last = out.isEmpty ? null : out.last;
        if (last != null && last.kind == MsgPartKind.answer) {
          out[out.length - 1] =
              MsgPart(last.kind, '${last.body}\n\n$rest'.trim());
        } else {
          out.add(MsgPart(MsgPartKind.answer, rest));
        }
      }
      break;
    }

    // 标签前面的散字：归到结论里（模型常在 <answer> 前写一句"好的"）
    final before = src.substring(cursor, open.start).trim();
    if (before.isNotEmpty) {
      out.add(MsgPart(MsgPartKind.answer, before));
    }

    final kind = open.kind;
    final close = '</${open.name}>';
    final closeAt = lower.indexOf(close, open.end);
    if (closeAt < 0) {
      // 没闭合：把剩下的全给它。写到一半被截断就是这样。
      final body = src.substring(open.end).trim();
      if (body.isNotEmpty) out.add(MsgPart(kind, body));
      break;
    }
    final body = src.substring(open.end, closeAt).trim();
    if (body.isNotEmpty) out.add(MsgPart(kind, body));
    cursor = closeAt + close.length;
  }

  if (out.isEmpty) return [MsgPart(MsgPartKind.answer, src)];
  return out;
}

class _Open {
  _Open(this.start, this.end, this.name, this.kind);
  final int start;
  final int end;
  final String name;
  final MsgPartKind kind;
}

bool _hasAnyTag(String src) {
  final lower = src.toLowerCase();
  for (final name in _tags.keys) {
    if (lower.contains('<$name')) return true;
  }
  return false;
}

_Open? _nextOpen(String lower, int from) {
  _Open? best;
  for (final e in _tags.entries) {
    final needle = '<${e.key}';
    var at = lower.indexOf(needle, from);
    while (at >= 0) {
      // 必须紧跟 `>` 或空白：`<answering>` 不是标签
      final after = at + needle.length;
      if (after >= lower.length) break;
      final c = lower.codeUnitAt(after);
      if (c == 0x3E || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09) {
        final close = lower.indexOf('>', after);
        if (close > 0) {
          if (best == null || at < best.start) {
            best = _Open(at, close + 1, e.key, e.value);
          }
          break;
        }
      }
      at = lower.indexOf(needle, after);
    }
  }
  return best;
}

/// `<artifacts>` 段 → 引用列表。
///
/// 一行一个，接受三种写法：
/// - `k016 四条主线 · 断点诊断`（id + 标题）
/// - `[[k016]]` / `[[ch012@片段]]`（模型自己的软链接语法）
/// - `ch454`
class ArtifactRef {
  const ArtifactRef(this.id, this.label);

  final String id;
  final String label;

  bool get isChapter => id.startsWith('ch');
}

List<ArtifactRef> parseArtifactLines(String body) {
  final out = <ArtifactRef>[];
  final seen = <String>{};
  for (final raw in body.split('\n')) {
    var line = raw.trim();
    if (line.isEmpty) continue;
    // 去掉列表符号与反引号
    line = line.replaceFirst(RegExp(r'^[-*·]\s*'), '').trim();
    line = line.replaceAll('`', '').trim();
    if (line.isEmpty) continue;

    String id;
    String label;
    final bracket = RegExp(r'\[\[([^\]]+)\]\]').firstMatch(line);
    if (bracket != null) {
      final target = bracket.group(1)!.trim();
      final hash = target.indexOf('#');
      id = (hash >= 0 ? target.substring(0, hash) : target.split('@').first).trim();
      label = hash >= 0 && hash < target.length - 1
          ? target.substring(hash + 1).trim()
          : target.split('@').skip(1).join('@').trim();
    } else {
      final m = RegExp(r'^(k\d+|ch\d+)\s*(.*)$', caseSensitive: false).firstMatch(line);
      if (m == null) continue;
      id = m.group(1)!;
      // `ch012@某个片段` / `k003：角色卡` 这类直写形式：去掉引导符号再当标题。
      // 不处理的话标签会渲染成「@某个片段」，多一个符号很难看。
      label = m.group(2)!.trim().replaceFirst(RegExp(r'^[@#:：\-]\s*'), '').trim();
    }
    if (id.isEmpty || !seen.add(id)) continue;
    out.add(ArtifactRef(id, label.isEmpty ? id : label));
  }
  return out;
}
