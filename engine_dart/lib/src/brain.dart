/// 外置大脑：OpenViking 风格的 `novel://` 分层上下文，落在文件上，不引入向量服务。
///
/// 借鉴的是机制，不是依赖：
/// - L0/L1/L2 三层 —— 从**已有账本**确定性生成（不额外调模型，不重复烧 token）；
/// - 目录递归检索 —— 先给 section 打分，再给叶节点打分，轨迹写盘可回看；
/// - 会话沉淀 —— 每轮归档成可读 Markdown，偏好候选进 inbox 等人确认；
/// - agent 经验 —— `commit()` 由 agent 显式写入，不靠黑盒抽取。
///
/// 刻意不做向量：小说的时间连续性比语义相似重要，见 docs/ARCHITECTURE.md。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'decision_ledger.dart';
import 'knowledge.dart';
import 'paths.dart';
import 'prefs_ledger.dart';
import 'store_api.dart';
import 'textio.dart' as textio;

part 'brain_index.dart';
part 'brain_memory.dart';

class BrainNode {
  BrainNode({
    required this.uri,
    required this.title,
    required this.l0,
    required this.l1,
    required this.source,
    this.children = 0,
  });

  final String uri;
  final String title;
  final String l0;
  final String l1;
  final String source;
  final int children;

  String get section {
    final p = uri.split('/');
    return p.length > 3 ? p[3] : '';
  }

  Map<String, Object?> toJson() => {
        'uri': uri,
        'title': title,
        'l0': l0,
        'l1': l1,
        'source': source,
        'children': children,
      };
}

class BrainHit {
  BrainHit(this.node, this.score, this.trace);

  final BrainNode node;
  final double score;
  final List<String> trace;
}

String _clip(String s, int n) {
  final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= n ? t : '${t.substring(0, n)}…';
}

class BrainStore {
  BrainStore(this.store, {this.actor = 'agent'});

  final StoreApi store;
  final String actor;

  String dirOf(String pid) => joinPath([store.root, pid, 'brain']);
  String entriesOf(String pid) => joinPath([dirOf(pid), 'memory', 'entries.jsonl']);
  String inboxOf(String pid) => joinPath([dirOf(pid), 'memory', 'inbox.jsonl']);
  String tracesOf(String pid) => joinPath([dirOf(pid), 'traces.jsonl']);

  List<Map<String, Object?>> _jsonl(String path) {
    final f = File(path);
    if (!f.existsSync()) return const [];
    final out = <Map<String, Object?>>[];
    for (final raw in textio.readText(f).split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is Map) out.add(v.map((k, v) => MapEntry('$k', v)));
      } catch (_) {}
    }
    return out;
  }

  void _append(String path, String line) {
    final f = File(path);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
  }

  /// BM25 轻量版：中文 bigram 复用知识库的分词，标题加权 3 / L0 加权 2 / L1 加权 1。
  List<BrainHit> find(String pid, String query, {String scope = '', int limit = 6}) {
    final all = nodes(pid)
        .where((n) => scope.isEmpty || n.uri.contains(scope))
        .toList();
    final terms = tokenize(query).toSet().toList();
    if (all.isEmpty || terms.isEmpty) return const [];
    final df = <String, int>{};
    final tf = <String, Map<String, int>>{};
    for (var i = 0; i < all.length; i++) {
      final m = <String, int>{};
      final field = '${all[i].title} ${all[i].title} ${all[i].title} ${all[i].l0} ${all[i].l0} ${all[i].l1}';
      for (final t in tokenize(field)) {
        m[t] = (m[t] ?? 0) + 1;
      }
      tf['$i'] = m;
      for (final t in terms) {
        if (m.containsKey(t)) df[t] = (df[t] ?? 0) + 1;
      }
    }
    final scored = <BrainHit>[];
    for (var i = 0; i < all.length; i++) {
      var s = 0.0;
      for (final t in terms) {
        final n = tf['$i']![t] ?? 0;
        if (n == 0) continue;
        final d = df[t] ?? 0;
        s += (1 + _ln(n.toDouble())) *
            _ln(1 + (all.length - d + 0.5) / (d + 0.5));
      }
      if (s > 0) scored.add(BrainHit(all[i], s, const []));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));
    // 轨迹：按 section 的最大分排序，留下「为什么先看了这里」。
    final bySection = <String, double>{};
    for (final h in scored) {
      final k = h.node.section;
      bySection[k] = bySection.containsKey(k) ? bySection[k]! : h.score;
    }
    final trace = bySection.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final trail = [
      for (final e in trace.take(3)) '${e.key}(${e.value.toStringAsFixed(2)})',
    ];
    final hits = scored.where((h) => h.node.children == 0).take(limit).map(
      (h) => BrainHit(h.node, h.score, trail),
    ).toList();
    // JSONL 必须一行一条：writeJson 是缩进多行格式，写进 jsonl 会把账本读废。
    _append(tracesOf(pid), jsonEncode({
      'at': DateTime.now().millisecondsSinceEpoch,
      'query': query,
      'scope': scope,
      'trace': trail,
      'hits': [for (final h in hits) '${h.node.uri}(${h.score.toStringAsFixed(2)})'],
    }));
    return hits;
  }

  static double _ln(double x) => x <= 0 ? 0 : math.log(x);

  String tree(String pid) {
    final groups = <String, List<BrainNode>>{};
    for (final n in nodes(pid)) {
      if (n.children == 0) groups.putIfAbsent(n.section, () => []).add(n);
    }
    if (groups.isEmpty) return '外置大脑还是空的：写知识库 / 做决策 / 调 brain_commit 后会自动长出节点。';
    return groups.entries.map((g) {
      final body = g.value.map((n) => '  ${n.uri}｜${n.l0}').join('\n');
      return '${g.key}/（${g.value.length}）\n$body';
    }).join('\n');
  }

  /// L2 现取：uri → 原始账本。**不缓存全文**，避免和真源漂移。
  String read(String pid, String uri, {String level = 'L1'}) {
    final node = nodes(pid).where((n) => n.uri == uri).toList();
    if (node.isEmpty) return '错误：外置大脑里没有 $uri（先 brain_tree 看有哪些）';
    final n = node.first;
    if (level == 'L0') return n.l0;
    if (level != 'L2') return '${n.title}\n${n.l1}';
    final src = n.source;
    String body;
    if (src.startsWith('kb:')) {
      body = KnowledgeBase(store).readText(pid, src.substring(3));
    } else if (src == 'log:decisions') {
      body = DecisionLog(store.root).all(pid).map((d) => d.line).join('\n');
    } else if (src == 'log:prefs') {
      body = PrefsLedger(store.root).active(pid).map((p) => '${p.kindLabel}：${p.text}').join('\n');
    } else if (src == 'log:facts') {
      body = (store.get(pid)?.facts ?? const []).map((f) => '${f.key}：${f.value}').join('\n');
    } else if (src == 'log:states') {
      body = (store.get(pid)?.states ?? const []).map((s) => '${s.character}：${s.condition}').join('\n');
    } else if (src.startsWith('entries:')) {
      final k = src.substring(8);
      body = _jsonl(entriesOf(pid))
          .where((e) => '${e['kind']}' == k)
          .map((e) => '${e['title']}：${e['content']}')
          .join('\n');
    } else if (src == 'sessions') {
      final d = Directory(joinPath([dirOf(pid), 'sessions']));
      body = d.existsSync()
          ? d.listSync().whereType<File>().map((f) =>
              '## ${f.path.split(RegExp(r'[\\/]')).last}\n${textio.readText(f)}').join('\n\n')
          : '';
    } else if (src.startsWith('file:')) {
      body = textio.readText(File(src.substring(5)));
    } else if (src.startsWith('section:')) {
      final k = src.substring(8);
      body = nodes(pid).where((x) => x.children == 0 && x.section == k).map((x) => '${x.title}\n${x.l1}').join('\n\n');
    } else {
      body = n.l1;
    }
    if (body.length > 6000) return '${body.substring(0, 6000)}\n…（还有 ${body.length - 6000} 字，用更细的 uri 再读）';
    return body.isEmpty ? '（这一层暂时没有内容）' : body;
  }
}
