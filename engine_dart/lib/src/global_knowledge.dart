/// 全局共享知识库：跨项目可读可写，写入必须逐次授权。
///
/// 设计要点（与 `docs/GLOBAL_KNOWLEDGE.md` 对应）：
///
/// 1. **共享是引用，不是复制**。私有资料勾上「共享」后不搬文件，
///    全局列表里出现一条 `~<pid>/<kid>` 的引用条目，读的时候现读。
///    复制意味着改一处同步两处，同步必然出错；而用户的心智是
///    「我把这条共享出去」，不是「我发了一份给全局」。
///
/// 2. **写入两步**：`prepare` 出票 → `commit` 执行。票是一次性、5 分钟过期。
///    **Agent 的工具只能拿到 prepare**，commit 只暴露给界面 ——
///    否则「每次写入必须授权」在 Agent 面前形同虚设。
///
/// 3. 全局清单**不缓存**：每次列的时候现合并各项目的 index。
///    几十个项目 × 几十条是一次毫秒级扫描，比维护增量同步（写错就是
///    「共享了却看不见」这类玄学 bug）便宜得多。
library;

import 'dart:convert';
import 'dart:io';

import 'knowledge.dart';
import 'paths.dart';
import 'revs.dart';
import 'store_api.dart';

/// 全局自有资料 id 前缀。引用型用 `~pid/kid`，两者不会撞。
const String globalPrefix = 'G';

class GlobalKnowledge {
  GlobalKnowledge(this.store, {this.actor = 'ui'});

  final StoreApi store;

  /// 谁在改：`ui` / `agent`。进版本链。
  final String actor;

  late final RevStore _revs = RevStore(store.root);

  String get root => joinPath([store.root, '_shared', 'knowledge']);
  String get indexFile => joinPath([root, 'index.json']);
  String get revsFile => joinPath([root, 'revs.json']);
  String get auditFile => joinPath([root, 'audit.jsonl']);
  String textFile(String id) => joinPath([root, 'text', '$id.md']);

  // ---------------------------------------------------------------- 读

  /// 全局库全量：自有的在前，引用型在后。不用授权。
  List<Map<String, Object?>> list() {
    final out = <Map<String, Object?>>[];

    for (final d in _ownDocs()) {
      out.add({
        'id': '${d['id']}',
        'title': '${d['title'] ?? ''}',
        'kind': '${d['kind'] ?? 'doc'}',
        'tags': d['tags'] ?? const <String>[],
        'chars': (d['chars'] as num?)?.toInt() ?? 0,
        'updated': (d['updated'] as num?)?.toDouble() ?? 0,
        'origin': 'own',
        'shared': true,
      });
    }

    // 引用：扫每个项目里标了 shared 的资料。
    //
    // **直接扫目录，不走 `store.listProjects()`。** 后者要求目录里存在
    // `project.json`；而历史书库用的是 `book.json`，一个都列举不出来 ——
    // 结果是「共享开了、换本书就看不见」，而且悄无声息。
    // 知识库索引在不在，和项目元数据叫什么名字没关系。
    final projectsDir = Directory(store.root);
    final pids = <String>[];
    if (projectsDir.existsSync()) {
      for (final d
          in projectsDir.listSync(followLinks: false).whereType<Directory>()) {
        final name = d.path.replaceAll('\\', '/').split('/').last;
        if (name.isEmpty || name.startsWith('_')) continue;
        pids.add(name);
      }
    }
    for (final pid in pids) {
      try {
        final idx = File(joinPath([store.root, pid, 'knowledge', 'index.json']));
        if (!idx.existsSync()) continue;
        final j = jsonDecode(idx.readAsStringSync());
        if (j is! Map) continue;
        final docs = j['docs'];
        if (docs is! List) continue;
        for (final x in docs) {
          if (x is! Map) continue;
          if (x['shared'] != true) continue;
          final kid = '${x['id'] ?? ''}';
          if (kid.isEmpty) continue;
          out.add({
            'id': '~$pid/$kid',
            'title': '${x['title'] ?? kid}',
            'kind': '${x['kind'] ?? 'doc'}',
            // 组名要带出来：共享条目在别人的知识库里也要归到自己那个组，
            // 丢了它就只能全堆在「未分组」。
            'group': '${x['group'] ?? ''}',
            'tags': x['tags'] ?? const <String>[],
            'chars': (x['chars'] as num?)?.toInt() ?? 0,
            'updated': (x['updated'] as num?)?.toDouble() ?? 0,
            'origin': 'ref',
            'project': pid,
            'kid': kid,
            'shared': true,
          });
        }
      } catch (_) {
        // 单个项目索引坏了不影响其它项目
      }
    }

    out.sort((a, b) {
      if (a['origin'] != b['origin']) return a['origin'] == 'own' ? -1 : 1;
      return ((b['updated'] as double?) ?? 0).compareTo((a['updated'] as double?) ?? 0);
    });
    return out;
  }

  /// 读正文。`G001` 读全局自有；`~pid/kid` 读那本书里的私有资料。
  /// 返回 null 表示条目不存在（或引用已悬空）。
  String? readText(String id) {
    final ref = _parseRef(id);
    if (ref != null) {
      try {
        final kb = KnowledgeBase(store);
        final docs = kb.listDocs(ref.$1).where((d) => d.id == ref.$2);
        if (docs.isEmpty) return null; // 悬空
        return kb.readText(ref.$1, ref.$2);
      } catch (_) {
        return null;
      }
    }
    try {
      final f = File(textFile(id));
      if (!f.existsSync()) return null;
      return f.readAsStringSync();
    } catch (_) {
      return null;
    }
  }

  /// 所有可读的全局片段（检索用）：自有 + 引用，引用型带来源标注。
  List<({String id, String title, String project, String text})> readable() {
    final out = <({String id, String title, String project, String text})>[];
    for (final d in list()) {
      final id = '${d['id']}';
      final text = readText(id);
      if (text == null || text.trim().isEmpty) continue;
      out.add((
        id: id,
        title: '${d['title'] ?? id}',
        project: '${d['project'] ?? ''}',
        text: text,
      ));
    }
    return out;
  }

  // ---------------------------------------------------------------- 写（内部）
  //
  // 这几个方法**不做事前授权**，只做实际写入。
  // 对外一律走 `prepare` / `commit`，别从别处调它们。

  String create(Map<String, Object?> body) {
    final id = _nextId();
    final title = '${body['title'] ?? ''}'.trim();
    final text = '${body['text'] ?? ''}';
    final doc = {
      'id': id,
      'title': title.isEmpty ? id : title,
      'kind': '${body['kind'] ?? 'doc'}',
      'tags': body['tags'] ?? const <String>[],
      'chars': text.replaceAll(RegExp(r'\s'), '').length,
      'created': _now(),
      'updated': _now(),
    };
    final docs = [..._ownDocs(), doc];
    _writeIndex(docs);
    final f = File(textFile(id))..parent.createSync(recursive: true);
    f.writeAsStringSync(text, flush: true);
    _revs.record(chainFile: File(revsFile), key: id, text: text, actor: actor);
    return id;
  }

  bool update(String id, Map<String, Object?> body) {
    final ref = _parseRef(id);
    if (ref != null) return false; // 引用型不能在这里改，得去源项目改
    final docs = [..._ownDocs()];
    final i = docs.indexWhere((d) => d['id'] == id);
    if (i < 0) return false;
    final d = docs[i];
    if (body['title'] != null) d['title'] = '${body['title']}'.trim();
    if (body['tags'] != null) d['tags'] = body['tags'];
    final text = body['text'];
    if (text is String) {
      final f = File(textFile(id))..parent.createSync(recursive: true);
      f.writeAsStringSync(text, flush: true);
      d['chars'] = text.replaceAll(RegExp(r'\s'), '').length;
      _revs.record(chainFile: File(revsFile), key: id, text: text, actor: actor);
    }
    d['updated'] = _now();
    _writeIndex(docs);
    return true;
  }

  bool remove(String id) {
    final docs = [..._ownDocs()];
    final before = docs.length;
    docs.removeWhere((d) => d['id'] == id);
    if (docs.length == before) return false;
    _writeIndex(docs);
    try {
      File(textFile(id)).deleteSync();
    } on FileSystemException {
      // 正文没了也不挡删索引
    }
    _revs.record(
        chainFile: File(revsFile), key: id, text: '', actor: actor, tomb: true);
    return true;
  }

  /// 私有资料共享开关。只改私有 index，不复制内容 —— 引用模型的关键。
  bool setShared(String pid, String kid, bool shared) =>
      KnowledgeBase(store, actor: actor).setShared(pid, kid, shared);

  // ---------------------------------------------------------------- 历史
  //
  // 全局库的改动同样进版本链（`_shared/knowledge/revs.json`）：
  // 公共区被人改了什么，比私有库更需要能追溯。

  /// 全局自有条目的版本链，新的在前。
  List<RevEntry> history(String id) {
    if (id.startsWith('~')) return const []; // 引用型的历史在源项目那边
    return _revs.history(File(revsFile), id).reversed.toList();
  }

  String? revisionText(String rev) => _revs.read(rev);

  /// 某版相对上一版的 diff。`b` 空表示当前正文。
  List<String> diffAgainst(String id, String a, String b) {
    final oldText = a.isEmpty ? '' : (_revs.read(a) ?? '');
    final newText = b.isEmpty ? (readText(id) ?? '') : (_revs.read(b) ?? '');
    return diffLines(oldText, newText);
  }

  // ---------------------------------------------------------------- 授权票据

  String _nextId() {
    var max = 0;
    for (final d in _ownDocs()) {
      final s = '${d['id']}';
      if (!s.startsWith(globalPrefix)) continue;
      final n = int.tryParse(s.substring(globalPrefix.length)) ?? 0;
      if (n > max) max = n;
    }
    return '$globalPrefix${(max + 1).toString().padLeft(3, '0')}';
  }

  (String, String)? _parseRef(String id) {
    if (!id.startsWith('~')) return null;
    final body = id.substring(1);
    final slash = body.indexOf('/');
    if (slash <= 0) return null;
    return (body.substring(0, slash), body.substring(slash + 1));
  }

  List<Map<String, Object?>> _ownDocs() {
    try {
      final f = File(indexFile);
      if (!f.existsSync()) return [];
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return [];
      final list = j['docs'];
      if (list is! List) return [];
      return [
        for (final x in list)
          if (x is Map) x.map((k, v) => MapEntry('$k', v))
      ];
    } catch (_) {
      return [];
    }
  }

  void _writeIndex(List<Map<String, Object?>> docs) {
    final f = File(indexFile)..parent.createSync(recursive: true);
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(jsonEncode({'docs': docs}), flush: true);
    tmp.renameSync(f.path);
  }

  void appendAudit(String op, String target, String result, String from) {
    try {
      final f = File(auditFile)..parent.createSync(recursive: true);
      f.writeAsStringSync(
          '${jsonEncode({'ts': _now(), 'op': op, 'target': target, 'result': result, 'from': from, 'by': actor})}\n',
          mode: FileMode.append,
          flush: true);
    } catch (_) {
      // 审计写不进去不该挡住主流程
    }
  }

  /// 最近的授权与写入记录，新的在前。
  List<Map<String, Object?>> readAudit({int limit = 50}) {
    try {
      final f = File(auditFile);
      if (!f.existsSync()) return const [];
      final lines = f.readAsLinesSync().reversed.take(limit);
      final out = <Map<String, Object?>>[];
      for (final l in lines) {
        if (l.trim().isEmpty) continue;
        try {
          final j = jsonDecode(l);
          if (j is Map) out.add(j.map((k, v) => MapEntry('$k', v)));
        } catch (_) {
          // 半行（断电）跳过
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static double _now() => DateTime.now().millisecondsSinceEpoch / 1000.0;

  // 供外部做存在性判断
  bool exists(String id) => readText(id) != null || _ownDocs().any((d) => d['id'] == id);
}

// ---------------------------------------------------------------- 票据
//
// 进程内内存票据：一次性、5 分钟过期。
// 落盘没意义 —— 重启后旧票本来就该作废。

const int ticketTtlSec = 300;

class _Ticket {
  _Ticket(this.op, this.payload);
  final String op;
  final Map<String, Object?> payload;
  final double ts = DateTime.now().millisecondsSinceEpoch / 1000.0;
}

final Map<String, _Ticket> _tickets = <String, _Ticket>{};
int _ticketSeq = 0;

/// 申请写入授权。返回 `{ticket, preview}`；preview 给界面弹确认卡用。
Map<String, Object?> prepareWrite({
  required String op,
  required Map<String, Object?> payload,
  required String fromProject,
}) {
  final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
  _tickets.removeWhere((_, t) => now - t.ts > ticketTtlSec);
  final ticket = 't-${++_ticketSeq}-${now.toInt()}';
  _tickets[ticket] = _Ticket(op, payload);
  final text = '${payload['text'] ?? ''}';
  return {
    'ticket': ticket,
    'preview': {
      'op': op,
      'title': '${payload['title'] ?? ''}',
      'target_id': '${payload['id'] ?? payload['target_id'] ?? ''}',
      'chars': text.replaceAll(RegExp(r'\s'), '').length,
      'from_project': fromProject,
      'expires_in': ticketTtlSec,
    },
  };
}

/// 凭证执行。**一次性**：取走即作废。票无效/过期返回 null。
///
/// **只该由界面调用** —— Agent 工具没有这条路，这是「必须授权」的物理保证。
(String, Map<String, Object?>)? takeTicket(String ticket) {
  final t = _tickets.remove(ticket);
  if (t == null) return null;
  final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
  if (now - t.ts > ticketTtlSec) return null;
  return (t.op, t.payload);
}
