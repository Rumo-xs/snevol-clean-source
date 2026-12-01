/// 任务树：一句话展开成一棵能后台跑、能续跑、能交付的树。
///
/// 为什么不是「一条流水线」：流水线断了就从头再来。写作要跑几十分钟、跨天，
/// 每完成一步就必须落盘 —— 下次打开软件从第一个没做完的节点接着走。
///
/// 落盘形态 `<书>/tasks/t001.json`：一个任务一个文件。
/// 不用单文件台账，是因为任务会带产物摘要和失败原因，写坏了不该连累其它任务。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'textio.dart';

/// 节点类型。够用就好 —— 加一类就要加一段 prompt 和一段自检。
const List<String> taskKinds = ['premise', 'cast', 'outline', 'chapter'];

class TaskNode {
  TaskNode({
    required this.id,
    required this.kind,
    required this.title,
    this.phase = 'pending',
    this.chapterId = '',
    this.attempts = 0,
    this.error = '',
    this.result = '',
    this.startedAt = 0,
    this.endedAt = 0,
  });

  final String id;

  /// premise / cast / outline / chapter
  final String kind;
  final String title;

  /// pending / running / done / failed
  String phase;
  String chapterId;
  int attempts;
  String error;

  /// 产物的一句话摘要，给进度面板看（不是全文）。
  String result;
  int startedAt;
  int endedAt;

  bool get done => phase == 'done';
  bool get givenUp => phase == 'failed';

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind,
        'title': title,
        'phase': phase,
        'chapter_id': chapterId,
        'attempts': attempts,
        'error': error,
        'result': result,
        'started_at': startedAt,
        'ended_at': endedAt,
      };

  factory TaskNode.fromJson(Map<String, Object?> j) => TaskNode(
        id: '${j['id'] ?? ''}',
        kind: '${j['kind'] ?? 'chapter'}',
        title: '${j['title'] ?? ''}',
        phase: '${j['phase'] ?? 'pending'}',
        chapterId: '${j['chapter_id'] ?? ''}',
        attempts: int.tryParse('${j['attempts'] ?? 0}') ?? 0,
        error: '${j['error'] ?? ''}',
        result: '${j['result'] ?? ''}',
        startedAt: int.tryParse('${j['started_at'] ?? 0}') ?? 0,
        endedAt: int.tryParse('${j['ended_at'] ?? 0}') ?? 0,
      );
}

class BookTask {
  BookTask({
    required this.id,
    required this.bookId,
    required this.goal,
    this.phase = 'pending',
    List<TaskNode>? nodes,
    int created = 0,
    this.updated = 0,
    this.stop = '',
    this.inTokens = 0,
    this.outTokens = 0,
  })  : nodes = nodes ?? <TaskNode>[],
        created = created == 0 ? DateTime.now().millisecondsSinceEpoch : created;

  final String id;
  final String bookId;

  /// 用户那一句话，原样存着 —— 后面每个节点都要回看它，别让人重说一遍。
  final String goal;

  /// pending / running / awaiting / done / failed
  String phase;
  final List<TaskNode> nodes;
  final int created;
  int updated;
  String stop;
  int inTokens;
  int outTokens;

  int get doneCount => nodes.where((n) => n.done).length;

  double get progress => nodes.isEmpty ? 0 : doneCount / nodes.length;

  /// 下一个该跑的节点：跳过已完成的，失败的不再自动重试（等人看）。
  TaskNode? nextNode() {
    for (final n in nodes) {
      if (!n.done && !n.givenUp) return n;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'book_id': bookId,
        'goal': goal,
        'phase': phase,
        'nodes': [for (final n in nodes) n.toJson()],
        'created': created,
        'updated': updated,
        'stop': stop,
        'input_tokens': inTokens,
        'output_tokens': outTokens,
        'progress': progress,
      };

  factory BookTask.fromJson(Map<String, Object?> j) => BookTask(
        id: '${j['id'] ?? ''}',
        bookId: '${j['book_id'] ?? ''}',
        goal: '${j['goal'] ?? ''}',
        phase: '${j['phase'] ?? 'pending'}',
        nodes: [
          for (final n in (j['nodes'] as List?) ?? const [])
            TaskNode.fromJson((n as Map).map((k, v) => MapEntry('$k', v)))
        ],
        created: int.tryParse('${j['created'] ?? 0}') ?? 0,
        updated: int.tryParse('${j['updated'] ?? 0}') ?? 0,
        stop: '${j['stop'] ?? ''}',
        inTokens: int.tryParse('${j['input_tokens'] ?? 0}') ?? 0,
        outTokens: int.tryParse('${j['output_tokens'] ?? 0}') ?? 0,
      );
}

class TaskStore {
  TaskStore(this.root);

  final String root;

  /// 单任务最多几章。防护性的：一次跑 300 章既不可能验收也顾不上。
  static const int maxChapters = 12;

  String dirOf(String pid) => joinPath([root, pid, 'tasks']);
  String pathOf(String pid, String tid) => joinPath([dirOf(pid), '$tid.json']);

  List<BookTask> list(String pid) {
    final dir = Directory(dirOf(pid));
    if (!dir.existsSync()) return const [];
    final out = <BookTask>[];
    for (final f in dir.listSync()) {
      if (f is! File || !f.path.endsWith('.json')) continue;
      final t = _read(f);
      if (t != null) out.add(t);
    }
    out.sort((a, b) => b.created.compareTo(a.created));
    return out;
  }

  BookTask? get(String pid, String tid) {
    final f = File(pathOf(pid, tid));
    if (!f.existsSync()) return null;
    return _read(f);
  }

  BookTask? _read(File f) {
    try {
      final j = jsonDecode(readText(f));
      if (j is! Map) return null;
      final t = BookTask.fromJson(j.map((k, v) => MapEntry('$k', v)));
      return t.id.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  BookTask create(String pid, {required String goal, int chapters = 3}) {
    final n = chapters.clamp(1, maxChapters);
    final id = _nextId(pid);
    final nodes = <TaskNode>[
      TaskNode(id: 'n1', kind: 'premise', title: '定前提'),
      TaskNode(id: 'n2', kind: 'cast', title: '设计人物'),
      TaskNode(id: 'n3', kind: 'outline', title: '排大纲（$n 章）'),
      for (var i = 1; i <= n; i++)
        TaskNode(id: 'n${3 + i}', kind: 'chapter', title: '第 $i 章'),
    ];
    final task = BookTask(
      id: id,
      bookId: pid,
      goal: goal.trim(),
      nodes: nodes,
      updated: DateTime.now().millisecondsSinceEpoch,
    );
    save(task);
    return task;
  }

  /// 原子替换：先写 .tmp 再 rename。任务文件坏了会丢掉「已经做到哪」，
  /// 而这个信息恰恰是续跑唯一的依据。
  void save(BookTask task) {
    task.updated = DateTime.now().millisecondsSinceEpoch;
    final path = pathOf(task.bookId, task.id);
    final dir = Directory(dirOf(task.bookId))..createSync(recursive: true);
    final tmp = File('${dir.path}/${task.id}.json.tmp');
    tmp.writeAsStringSync(jsonEncode(task.toJson()), flush: true);
    tmp.renameSync(path);
  }

  String _nextId(String pid) {
    var max = 0;
    for (final t in list(pid)) {
      final v = int.tryParse(t.id.replaceFirst('t', '')) ?? 0;
      if (v > max) max = v;
    }
    return 't${(max + 1).toString().padLeft(3, '0')}';
  }
}
