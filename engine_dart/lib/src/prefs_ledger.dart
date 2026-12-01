/// 偏好账本：用户说过的「别这么写」和「以后都要这样」，落成可累积的硬约束。
///
/// 为什么单开一本账，而不是复用 `book.styleProfile` 那个字符串：
/// - **要能追溯**（这条是用户哪次说的），才知道它是不是已经被后面的意见推翻了；
/// - **要能单独撤销**（「上次说别用破折号，这次算了」），不能整段重写；
/// - **要能按范围生效**（全书 / 某卷 / 某章），写第 3 卷时不该还背着第 1 卷的临时要求。
///
/// 落盘是 append-only 的 `memory/prefs.jsonl`，一行一个操作：
/// ```
/// {"op":"add","id":"p001","at":1761…,"kind":"ban","scope":"book","text":"不写内心独白"}
/// {"op":"retire","id":"p001","at":1761…}
/// ```
/// 撤销不删行，读时回放 —— 推翻自己必须留痕，这样「这条为什么没了」永远查得到。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'textio.dart';

/// 三类约束，注入的位置完全不同，别混：
/// - `ban` / `require` 进 system 硬约束，写之前就知道；
/// - `taste` 只进审阅评分维度，不限制发挥。
const List<String> prefKinds = ['ban', 'require', 'taste'];

class Preference {
  Preference({
    required this.id,
    required this.at,
    this.kind = 'taste',
    this.scope = 'book',
    required this.text,
    this.evidence = '',
    this.retired = false,
  });

  final String id;
  final int at;
  String kind;
  String scope;
  String text;
  String evidence;
  bool retired;

  bool get hard => kind == 'ban' || kind == 'require';

  String get kindLabel => switch (kind) {
        'ban' => '禁止',
        'require' => '必须',
        _ => '偏好',
      };

  String get display =>
      '[$id · $kindLabel${scope == 'book' ? '' : ' · $scope'}] $text';

  Map<String, Object?> toJson() => {
        'id': id,
        'at': at,
        'kind': kind,
        'scope': scope,
        'text': text,
        'evidence': evidence,
        'retired': retired,
      };
}

class PrefsLedger {
  PrefsLedger(this.root);

  /// 书库根目录（`StoreApi.root`），账本落在 `<root>/<pid>/memory/prefs.jsonl`。
  final String root;

  /// 注入 system 的硬约束条数上限。超了就丢最近的 —— 规矩太多等于没有规矩。
  static const int maxRules = 12;

  String pathOf(String pid) => joinPath([root, pid, 'memory', 'prefs.jsonl']);

  // ---------------------------------------------------------------- 读

  /// 回放全部操作。坏行直接跳过：账本是副产品，不能因为一行写坏就打不开书。
  List<Preference> all(String pid) {
    final f = File(pathOf(pid));
    if (!f.existsSync()) return const [];
    final out = <Preference>[];
    final byId = <String, Preference>{};
    for (final raw in readText(f).split('\n')) {
      var line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('\uFEFF')) line = line.substring(1);
      Object? j;
      try {
        j = jsonDecode(line);
      } catch (_) {
        continue;
      }
      if (j is! Map) continue;
      final op = '${j['op'] ?? 'add'}';
      final id = '${j['id'] ?? ''}'.trim();
      if (id.isEmpty) continue;
      if (op == 'retire') {
        byId[id]?.retired = true;
        continue;
      }
      if (op != 'add') continue;
      final text = '${j['text'] ?? ''}'.trim();
      if (text.isEmpty) continue;
      final p = Preference(
        id: id,
        at: int.tryParse('${j['at'] ?? 0}') ?? 0,
        kind: normalizeKind('${j['kind'] ?? ''}', text),
        scope: _normScope('${j['scope'] ?? ''}'),
        text: text,
        evidence: '${j['evidence'] ?? ''}'.trim(),
      );
      byId[id] = p;
      out.add(p);
    }
    return out;
  }

  List<Preference> active(String pid) =>
      [for (final p in all(pid)) if (!p.retired) p];

  /// 写这一章时该带上的硬约束（按 scope 过滤，只留 ban / require）。
  List<Preference> hardFor(String pid, {String chapterId = '', int volume = 0}) {
    final out = <Preference>[];
    for (final p in active(pid)) {
      if (!p.hard) continue;
      if (_inScope(p.scope, chapterId: chapterId, volume: volume)) out.add(p);
    }
    out.sort((a, b) => a.at.compareTo(b.at));
    return out.length <= maxRules ? out : out.sublist(0, maxRules);
  }

  /// 拼成注入 system 的若干行（`禁止：…` / `必须：…`）。空账本返回空表。
  List<String> hardRulesFor(String pid,
          {String chapterId = '', int volume = 0}) =>
      [for (final p in hardFor(pid, chapterId: chapterId, volume: volume))
        '${p.kindLabel}：${p.text}'];

  // ---------------------------------------------------------------- 写

  Preference? add(
    String pid, {
    required String text,
    String kind = '',
    String scope = '',
    String evidence = '',
  }) {
    final t = text.trim();
    if (t.isEmpty) return null;
    final k = normalizeKind(kind, t);
    final s = _normScope(scope);
    final id = 'p${_nextSeq(all(pid)).toString().padLeft(3, '0')}';
    final at = DateTime.now().millisecondsSinceEpoch;
    _append(pid, {
      'op': 'add',
      'id': id,
      'at': at,
      'kind': k,
      'scope': s,
      'text': t,
      'evidence': evidence.trim(),
    });
    return Preference(
        id: id, at: at, kind: k, scope: s, text: t, evidence: evidence.trim());
  }

  /// 撤销一条。找不到（或已经撤销）返回 false，调用方据此回一句人话。
  bool retire(String pid, String id) {
    Preference? target;
    for (final p in all(pid)) {
      if (p.id == id) {
        target = p;
        break;
      }
    }
    if (target == null || target.retired) return false;
    _append(pid, {
      'op': 'retire',
      'id': target.id,
      'at': DateTime.now().millisecondsSinceEpoch,
    });
    return true;
  }

  void _append(String pid, Map<String, Object?> row) {
    final f = File(pathOf(pid))..parent.createSync(recursive: true);
    f.writeAsStringSync('${jsonEncode(row)}\n',
        mode: FileMode.append, flush: true);
  }

  // ---------------------------------------------------------------- 内部

  int _nextSeq(List<Preference> all) {
    var max = 0;
    for (final p in all) {
      final n = int.tryParse(p.id.replaceFirst('p', '')) ?? 0;
      if (n > max) max = n;
    }
    return max + 1;
  }
}

/// 模型常常不填 kind。按措辞兜一个，总比全落成 taste（只在审阅时扣分）强。
///
/// 判 ban 优先于 require：「不要多用对话」同时踩两边，语义上它是禁止。
String normalizeKind(String raw, String text) {
  final k = raw.trim();
  if (prefKinds.contains(k)) return k;
  final t = text.replaceAll(RegExp(r'\s+'), '');
  if (RegExp(r'(不要|别|不能|不许|避免|禁止|不再|少用|不[写用说给把做])').hasMatch(t)) {
    return 'ban';
  }
  if (RegExp(r'(必须|一定|每次|每章|每回|都要|务必|多用|多写|尽量)').hasMatch(t)) {
    return 'require';
  }
  return 'taste';
}

String _normScope(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return 'book';
  if (s == 'book') return 'book';
  if (RegExp(r'^volume:\d+$').hasMatch(s)) return s;
  if (RegExp(r'^chapter:[A-Za-z0-9_-]+$').hasMatch(s)) return s;
  return 'book';
}

bool _inScope(String scope, {required String chapterId, required int volume}) {
  if (scope == 'book') return true;
  if (scope.startsWith('volume:')) {
    if (volume <= 0) return false;
    return scope.substring(7) == '$volume';
  }
  if (scope.startsWith('chapter:')) {
    if (chapterId.isEmpty) return false;
    return scope.substring(8) == chapterId;
  }
  return true;
}
