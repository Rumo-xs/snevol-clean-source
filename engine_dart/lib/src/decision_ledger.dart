/// 决策台账：**这一轮做完了什么、结论是什么、为什么**。
///
/// 与 `chat/turns.jsonl` 的分工要说清，否则会重复存两遍：
/// - `turns` 是给人看的对话原文（正文、工具明细全在），会很长；
/// - `decisions` 是给模型看的摘要（短、带 refs），真正灌进上下文的是它。
///
/// 为什么需要它：只回灌对话历史不够。写到第 40 章时，前面 39 轮的对话早就被
/// 挤出窗口了，但「第 12 章的账本伏笔收在结尾」这个**结论**必须一直记着 ——
/// 这正是 super-agent 里 Router 层作为「序点与记忆」的那部分职责。
/// Snevol 的 Router 不常驻内存，所以连续性只能靠盘上这本账 + 每轮重新装配。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'textio.dart';

class Decision {
  Decision({
    required this.id,
    required this.at,
    this.turnId = '',
    required this.goal,
    required this.outcome,
    List<String>? actions,
    List<String>? refs,
    this.model = '',
    this.inTokens = 0,
    this.outTokens = 0,
  })  : actions = actions ?? <String>[],
        refs = refs ?? <String>[];

  final String id;
  final int at;
  final String turnId;

  /// 用户当时要什么（原话，截断）。
  final String goal;

  /// 它给出的结论（`final` 的正文，截断）。
  final String outcome;

  /// 干了哪些写操作，如 `write_chapter ch012`。
  final List<String> actions;

  /// 关联对象 id：章 / 角色 / 伏笔 / 知识条目。链式召回靠它跳。
  final List<String> refs;

  final String model;
  final int inTokens;
  final int outTokens;

  /// 灌进上下文的单行形态。要短 —— 三条就占满预算的写法不行。
  String get line {
    final tag = refs.isEmpty ? '' : '[${refs.take(3).join(',')}] ';
    final act = actions.isEmpty ? '' : '（${actions.take(3).join('；')}）';
    return '$tag$goal → $outcome$act';
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'at': at,
        'turn_id': turnId,
        'goal': goal,
        'outcome': outcome,
        'actions': actions,
        'refs': refs,
        'model': model,
        'input_tokens': inTokens,
        'output_tokens': outTokens,
      };

  factory Decision.fromJson(Map<String, Object?> j) => Decision(
        id: '${j['id'] ?? ''}',
        at: int.tryParse('${j['at'] ?? 0}') ?? 0,
        turnId: '${j['turn_id'] ?? ''}',
        goal: '${j['goal'] ?? ''}',
        outcome: '${j['outcome'] ?? ''}',
        actions: [for (final a in (j['actions'] as List?) ?? const []) '$a'],
        refs: [for (final r in (j['refs'] as List?) ?? const []) '$r'],
        model: '${j['model'] ?? ''}',
        inTokens: int.tryParse('${j['input_tokens'] ?? 0}') ?? 0,
        outTokens: int.tryParse('${j['output_tokens'] ?? 0}') ?? 0,
      );
}

class DecisionLog {
  DecisionLog(this.root);

  final String root;

  /// 一次注入多少条。多了会挤掉正文与伏笔 —— 结论类信息的价值随条数快速衰减。
  static const int inlineCount = 3;

  String pathOf(String pid) => joinPath([root, pid, 'memory', 'decisions.jsonl']);

  List<Decision> all(String pid) {
    final f = File(pathOf(pid));
    if (!f.existsSync()) return const [];
    final out = <Decision>[];
    for (final raw in readText(f).split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      Object? j;
      try {
        j = jsonDecode(line);
      } catch (_) {
        continue;
      }
      if (j is! Map) continue;
      final d = Decision.fromJson(j.map((k, v) => MapEntry('$k', v)));
      if (d.goal.isEmpty && d.outcome.isEmpty) continue;
      out.add(d);
    }
    return out;
  }

  /// 最近几条（全量注入用的就是它）。
  List<Decision> recent(String pid, {int n = inlineCount}) {
    final rows = all(pid);
    if (rows.length <= n) return rows;
    return rows.sublist(rows.length - n);
  }

  /// 链式召回：按章节强命中 + 关键词弱命中。分数相同取更新的。
  ///
  /// 不做向量检索 —— 小说的时间连续性比语义相似重要，把 30 章前的同场景
  /// 拉回来是负收益（这条结论在 `docs/ARCHITECTURE.md` 里已经吃过教训）。
  List<Decision> matching(String pid,
      {String chapterId = '', String text = '', int limit = 4}) {
    final scored = <MapEntry<Decision, int>>[];
    for (final d in all(pid)) {
      var s = 0;
      if (chapterId.isNotEmpty && d.refs.contains(chapterId)) s += 10;
      for (final r in d.refs) {
        if (r.length >= 2 && text.contains(r)) s += 5;
      }
      if (text.isNotEmpty && d.goal.contains(text)) s += 3;
      if (s > 0) scored.add(MapEntry(d, s));
    }
    scored.sort((a, b) {
      final byScore = b.value.compareTo(a.value);
      return byScore != 0 ? byScore : b.key.at.compareTo(a.key.at);
    });
    return [for (final e in scored.take(limit)) e.key];
  }

  Decision add(
    String pid, {
    required String goal,
    required String outcome,
    String turnId = '',
    List<String> actions = const [],
    List<String> refs = const [],
    String model = '',
    int inTokens = 0,
    int outTokens = 0,
  }) {
    final rows = all(pid);
    final id = 'd${(rows.length + 1).toString().padLeft(3, '0')}';
    final d = Decision(
      id: id,
      at: DateTime.now().millisecondsSinceEpoch,
      turnId: turnId,
      goal: _clip(goal, 120),
      outcome: _clip(outcome, 300),
      actions: actions,
      refs: refs.toSet().toList(),
      model: model,
      inTokens: inTokens,
      outTokens: outTokens,
    );
    final f = File(pathOf(pid))..parent.createSync(recursive: true);
    f.writeAsStringSync('${jsonEncode(d.toJson())}\n',
        mode: FileMode.append, flush: true);
    return d;
  }

  static String _clip(String s, int n) {
    final t = s.trim().replaceAll(RegExp(r'\s+'), ' ');
    return t.length <= n ? t : '${t.substring(0, n)}…';
  }
}
