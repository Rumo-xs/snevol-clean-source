/// **进程级任务台账**：把「这一轮在干什么、做到哪了」锚定在引擎进程上，
/// 而不是 Flutter 的内存里。
///
/// 为什么必须有（2026-11-20 用户实测）：
/// - 切界面 / 切项目 / 重启界面，正在跑的那一轮现场（`agentSteps`/`agentResult`）
///   只活在 `_panelSnaps` 这个内存 Map 里，一丢就再也不知道任务还在不在跑；
/// - 已落库的轮次里，`write_pipeline` 把 `steps` 写成**数字**，
///   前端按 **List** 读，执行过程明细恒为空 —— 只剩一句结论。
///
/// 这一层补的是「运行中的真相」：`AgentJobStore` 每轮建一个 JSON，
/// 实时写 status / steps / last_event；进程重启时 `recover()` 把
/// 还标着 running 的旧任务判成 `interrupted`（进程都没了，不可能还在跑）。
/// 前端任何时候都能 `GET /v1/projects/:pid/jobs/active` 把现场接回来。
///
/// 这不是聊天记录：`chat/turns.jsonl` 是**结果**，
/// `agent/jobs/*.json` 是**过程与当前状态**。两者分工明确，不许互相替代。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'textio.dart';

class AgentJob {
  AgentJob({
    required this.id,
    required this.pid,
    required this.instruction,
    this.status = 'running',
    this.model = '',
    this.started = 0,
    this.updated = 0,
    this.steps = const [],
    this.result = '',
    this.error = '',
    this.stop = '',
    this.chapterId = '',
    this.inputTokens = 0,
    this.outputTokens = 0,
  });

  final String id;
  final String pid;
  final String instruction;
  String status; // running / done / stopped / error / interrupted
  String model;
  int started;
  int updated;

  /// 给面板看的步骤行。每条 `{'type','name','detail','chars'...}`，
  /// 与 `ChatStep` 同形状 —— 前端不需要为「恢复现场」写第二套解析。
  List<Map<String, Object?>> steps;
  String result;
  String error;
  String stop;
  String chapterId;
  int inputTokens;
  int outputTokens;

  bool get active => status == 'running';

  Map<String, Object?> toJson() => {
        'id': id,
        'pid': pid,
        'instruction': instruction,
        'status': status,
        'model': model,
        'started': started,
        'updated': updated,
        'steps': steps,
        'result': result,
        'error': error,
        'stop': stop,
        'chapter_id': chapterId,
        'input_tokens': inputTokens,
        'output_tokens': outputTokens,
      };

  factory AgentJob.fromJson(Map<String, Object?> j) => AgentJob(
        id: '${j['id'] ?? ''}',
        pid: '${j['pid'] ?? ''}',
        instruction: '${j['instruction'] ?? ''}',
        status: '${j['status'] ?? 'running'}',
        model: '${j['model'] ?? ''}',
        started: (j['started'] as num?)?.toInt() ?? 0,
        updated: (j['updated'] as num?)?.toInt() ?? 0,
        steps: [
          for (final e in (j['steps'] as List?) ?? const [])
            if (e is Map) e.map((k, v) => MapEntry('$k', v)),
        ],
        result: '${j['result'] ?? ''}',
        error: '${j['error'] ?? ''}',
        stop: '${j['stop'] ?? ''}',
        chapterId: '${j['chapter_id'] ?? ''}',
        inputTokens: (j['input_tokens'] as num?)?.toInt() ?? 0,
        outputTokens: (j['output_tokens'] as num?)?.toInt() ?? 0,
      );

  /// 面板恢复现场用的最小形状。
  Map<String, Object?> get activeView => {
        'id': id,
        'instruction': instruction,
        'status': status,
        'steps': steps,
        'result': result,
        'error': error,
        'stop': stop,
        'model': model,
        'elapsed_ms':
            started > 0 ? (updated - started) : 0,
        'input_tokens': inputTokens,
        'output_tokens': outputTokens,
      };
}

class AgentJobStore {
  AgentJobStore(this.root);

  final String root;

  String _dir(String pid) => joinPath([root, pid, 'agent', 'jobs']);

  File _file(String pid, String id) => File(joinPath([_dir(pid), '$id.json']));

  /// 进程启动时把上一进程遗留的 running 判成 interrupted。
  ///
  /// 不删文件：用户要能看见「上一轮断在这里」，而不是凭空消失。
  /// 返回被标的数量（写日志用）。
  int recover() {
    final base = Directory(joinPath([root]));
    if (!base.existsSync()) return 0;
    var n = 0;
    for (final pd in base.listSync().whereType<Directory>()) {
      final d = Directory(joinPath([pd.path, 'agent', 'jobs']));
      if (!d.existsSync()) continue;
      for (final f in d.listSync().whereType<File>()) {
        if (!f.path.endsWith('.json')) continue;
        try {
          final j = AgentJob.fromJson(
              (jsonDecode(readText(f)) as Map).map((k, v) => MapEntry('$k', v)));
          if (j.status != 'running') continue;
          j.status = 'interrupted';
          j.stop = '引擎已重启，这一轮没跑完（现场保留，可照原指令重发）';
          j.updated = DateTime.now().millisecondsSinceEpoch;
          save(j);
          n++;
        } catch (_) {
          // 坏文件不阻断其它任务恢复
        }
      }
    }
    return n;
  }

  AgentJob start(String pid, String instruction,
      {String model = '', String chapterId = ''}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = 'j$now';
    final job = AgentJob(
      id: id,
      pid: pid,
      instruction: instruction,
      model: model,
      chapterId: chapterId,
      started: now,
      updated: now,
    );
    save(job);
    return job;
  }

  AgentJob? load(String pid, String id) {
    final f = _file(pid, id);
    if (!f.existsSync()) return null;
    try {
      return AgentJob.fromJson(
          (jsonDecode(readText(f)) as Map).map((k, v) => MapEntry('$k', v)));
    } catch (_) {
      return null;
    }
  }

  /// 该书最近的轮次，新的在前。
  List<AgentJob> list(String pid, {int limit = 20}) {
    final d = Directory(_dir(pid));
    if (!d.existsSync()) return const [];
    final out = <AgentJob>[];
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      final j = load(pid, f.uri.pathSegments.last.replaceFirst('.json', ''));
      if (j != null) out.add(j);
    }
    out.sort((a, b) => b.updated.compareTo(a.updated));
    return out.length <= limit ? out : out.sublist(0, limit);
  }

  AgentJob? active(String pid) {
    for (final j in list(pid, limit: 50)) {
      if (j.active) return j;
    }
    return null;
  }

  void save(AgentJob job) {
    job.updated = DateTime.now().millisecondsSinceEpoch;
    final f = _file(job.pid, job.id)..parent.createSync(recursive: true);
    final tmp = File('${f.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(job.toJson()),
        flush: true);
    try {
      tmp.renameSync(f.path);
    } on FileSystemException {
      f.writeAsStringSync(tmp.readAsStringSync(), flush: true);
      try {
        tmp.deleteSync();
      } catch (_) {}
    }
  }

  /// 追加一条步骤。**限制条数**：长任务几百步不能让单个 JSON 无限长。
  /// 把一条运行事件投影成**前端 AgentEvent.fromJson 能直接读的形状**。
  ///
  /// 这里踩过一次坑（2026-11-20）：台账原来只写 `detail`，而面板的
  /// `_stepRow()` 读的是 `preview` / `content` / `hint` / `args` ——
  /// 恢复出来的步骤行**全是空白**，看着像"现场丢了"其实字段对不上。
  /// 所以这里保留事件的原始键，只在缺失时补一个 `preview`。
  void step(AgentJob job, Map<String, Object?> ev) {
    final row = <String, Object?>{...ev};
    // 正文分片不进台账，但 `content` 可能来自 sub_note / 短提示，保留即可
    final preview = ev['preview'] ?? ev['detail'] ?? ev['message'] ?? ev['hint'];
    if (preview != null && !row.containsKey('preview')) row['preview'] = preview;
    if (row.containsKey('detail') && !row.containsKey('preview')) {
      row['preview'] = row['detail'];
    }
    // 统一裁掉过长的单行，避免台账膨胀（正文分片本来就不写进来）
    final p = row['preview'];
    if (p != null) {
      final t = '$p'.replaceAll(RegExp(r'\s+'), ' ');
      row['preview'] = t.length > 240 ? '${t.substring(0, 240)}…' : t;
    }
    job.steps = [...job.steps, row];
    if (job.steps.length > 200) {
      job.steps = job.steps.sublist(job.steps.length - 200);
    }
    save(job);
  }
}
