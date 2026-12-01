/// 运行时三件套：**任务队列、取消令牌、记账**。
///
/// 为什么单独一层：Python 版这三件事散在各处 —— 后台回落用裸 `create_task`、
/// 摘要用线程、取消靠断开连接、记账写在 router 与 runner 两个地方。结果就是
/// 「连按保存叠 N 路 LLM」「取消后留下半截」「积分一条都没记」这类问题，
/// 每一个都不是写错了，而是**结构上允许它发生**。
///
/// 这里的约定：
/// - 任何后台活都必须走 [JobQueue]，带 key（幂等）、优先级、截止时间；
/// - 任何长动作都必须收 [CancelToken]，取消是协作式的；
/// - 任何模型调用都必须产一条 [CallRecord]，落 jsonl，一行一次调用。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 引擎版本。**唯一来源** —— `/health`、`/openapi.json`、发往上游的
/// `User-Agent`（opencode 文档模板里要求带）都从这里取，别各写一份。
const String engineVersion = '0.1.0';

// ---------------------------------------------------------------- 取消

class JobCancelled implements Exception {
  JobCancelled(this.reason);

  final String reason;

  @override
  String toString() => 'JobCancelled($reason)';
}

/// 协作式取消。被取消的代码在安全点调 [throwIfCancelled]，
/// 或者用 [onCancel] 挂上"掐断上游流"的动作。
class CancelToken {
  bool _cancelled = false;
  String _reason = '';
  final List<void Function()> _hooks = [];

  bool get isCancelled => _cancelled;
  String get reason => _reason;

  void cancel([String reason = '已取消']) {
    if (_cancelled) return;
    _cancelled = true;
    _reason = reason;
    for (final hook in [..._hooks]) {
      try {
        hook();
      } catch (_) {
        // 清理动作失败不影响别的
      }
    }
    _hooks.clear();
  }

  void onCancel(void Function() fn) {
    if (_cancelled) {
      fn();
      return;
    }
    _hooks.add(fn);
  }

  void throwIfCancelled() {
    if (_cancelled) throw JobCancelled(_reason);
  }
}

// ---------------------------------------------------------------- 队列

enum JobPriority { user, background, housekeeping }

enum JobState { queued, running, done, failed, cancelled, timedOut }

class JobSnapshot {
  const JobSnapshot({
    required this.key,
    required this.kind,
    required this.state,
    required this.priority,
    this.error = '',
    this.startedAt = 0,
    this.endedAt = 0,
  });

  final String key;
  final String kind;
  final JobState state;
  final JobPriority priority;
  final String error;
  final double startedAt;
  final double endedAt;

  bool get running => state == JobState.running;
}

class _Job {
  _Job(this.key, this.kind, this.priority, this.body, this.deadline, this.seq);

  final String key;
  final String kind;
  final JobPriority priority;
  final Future<void> Function(CancelToken token) body;
  final Duration? deadline;
  final int seq;

  final CancelToken token = CancelToken();
  JobState state = JobState.queued;
  String error = '';
  bool deadlineHit = false;
  double startedAt = 0;
}

/// 单一后台队列：按 key 去重、按优先级出队、有并发上限和截止时间。
///
/// 「同一 key 后来的取代先来的」是刻意的：用户连按三次保存，只有最后一次的正文
/// 有意义；跑三遍既费钱又会用旧正文覆盖新结果。
class JobQueue {
  JobQueue({this.concurrency = 2, this.onChange});

  final int concurrency;
  final void Function(JobSnapshot snapshot)? onChange;

  final List<_Job> _queued = [];
  final Map<String, _Job> _running = {};
  final Map<String, JobSnapshot> _history = {};
  int _seq = 0;
  bool _pumping = false;

  int get runningCount => _running.length;
  int get queuedCount => _queued.length;

  List<JobSnapshot> get snapshots => [
        for (final j in _queued)
          JobSnapshot(key: j.key, kind: j.kind, state: JobState.queued,
              priority: j.priority),
        for (final j in _running.values)
          JobSnapshot(key: j.key, kind: j.kind, state: JobState.running,
              priority: j.priority, startedAt: j.startedAt),
      ];

  /// 入队。返回当前这次任务的状态快照（之后用 [snapshots] 或 [onChange] 跟进）。
  ///
  /// - 同 key 还在排队 → 直接替换（旧的取消，新的排到原位置）
  /// - 同 key 正在跑 → `replace=true` 时取消旧的（协作式）再排新的
  /// - `replace=false` 时，同 key 存在就什么都不做（幂等的"只做一次"）
  JobSnapshot enqueue(
    String key,
    String kind,
    Future<void> Function(CancelToken token) body, {
    JobPriority priority = JobPriority.background,
    Duration? deadline,
    bool replace = true,
  }) {
    final queuedIdx = _queued.indexWhere((j) => j.key == key);
    if (queuedIdx >= 0) {
      if (!replace) return _snap(_queued[queuedIdx]);
      final old = _queued.removeAt(queuedIdx);
      old.token.cancel('被新的同 key 任务取代');
    }
    final active = _running[key];
    if (active != null) {
      if (!replace) return _snap(active);
      active.token.cancel('被新的同 key 任务取代');
    }

    final job = _Job(key, kind, priority, body, deadline, _seq++);
    // 插在「优先级更高或同级但更早」的后面
    var at = _queued.indexWhere((j) => j.priority.index > priority.index);
    if (at < 0) at = _queued.length;
    _queued.insert(at, job);
    _emit(_snap(job));
    unawaited(_pump());
    return _snap(job);
  }

  /// 取消某个 key 的任务（排队中或运行中）。UI 的「停止」按钮用这个。
  bool cancel(String key, [String reason = '用户取消']) {
    for (final j in [..._queued]) {
      if (j.key != key) continue;
      _queued.remove(j);
      j.token.cancel(reason);
      j.state = JobState.cancelled;
      j.error = reason;
      _emit(_snap(j));
      return true;
    }
    final active = _running[key];
    if (active != null) {
      active.token.cancel(reason);
      return true;
    }
    return false;
  }

  /// 等所有任务结束（测试与「关窗前收尾」用）。
  Future<void> drain({Duration timeout = const Duration(seconds: 30)}) async {
    final deadline = DateTime.now().add(timeout);
    while ((_running.isNotEmpty || _queued.isNotEmpty) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_running.length < concurrency && _queued.isNotEmpty) {
        final job = _queued.removeAt(0);
        _running[job.key] = job;
        job.state = JobState.running;
        job.startedAt = _now();
        _emit(_snap(job));
        unawaited(_run(job));
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _run(_Job job) async {
    Timer? timer;
    if (job.deadline != null) {
      timer = Timer(job.deadline!, () {
        job.deadlineHit = true;
        job.token.cancel('超过 ${job.deadline!.inSeconds} 秒未完成');
      });
    }
    try {
      await job.body(job.token);
      job.state = job.token.isCancelled ? JobState.cancelled : JobState.done;
      if (job.state == JobState.cancelled) job.error = job.token.reason;
    } on JobCancelled catch (e) {
      job.state = job.deadlineHit ? JobState.timedOut : JobState.cancelled;
      job.error = e.reason;
    } catch (e) {
      // 超时与真失败要分清：超时是 token 被我们掐的
      if (job.token.isCancelled) {
        job.state = JobState.timedOut;
        job.error = job.token.reason;
      } else {
        job.state = JobState.failed;
        job.error = '$e';
      }
    } finally {
      timer?.cancel();
      _running.remove(job.key);
      job.error = job.error.isEmpty ? '' : job.error;
      _emit(_snap(job));
      unawaited(_pump());
    }
  }

  JobSnapshot _snap(_Job job) => JobSnapshot(
        key: job.key,
        kind: job.kind,
        state: job.state,
        priority: job.priority,
        error: job.error,
        startedAt: job.startedAt,
        endedAt: job.state.index >= JobState.done.index ? _now() : 0,
      );

  void _emit(JobSnapshot snap) {
    _history[snap.key] = snap;
    onChange?.call(snap);
  }

  JobSnapshot? lastOf(String key) => _history[key];
}

double _now() => DateTime.now().millisecondsSinceEpoch / 1000.0;

// ---------------------------------------------------------------- 记账

/// 一次模型调用的账。token 与积分分开记：前者永远有，后者取决于渠道。
class CallRecord {
  const CallRecord({
    required this.bookId,
    required this.purpose,
    required this.provider,
    required this.model,
    required this.ms,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.cachedTokens = 0,
    this.creditsUsed,
    this.ok = true,
    this.error = '',
    this.finish = '',
    this.streamEnd = '',
    this.frames = 0,
    this.cut = '',
    this.ts = 0,
  });

  final String bookId;
  final String purpose;
  final String provider;
  final String model;
  final int ms;
  final int inputTokens;
  final int outputTokens;
  final int cachedTokens;
  final double? creditsUsed;
  final bool ok;
  final String error;

  /// 上游的 `finish_reason` / `stop_reason`。**空串本身就是证据**：
  /// 说明这一轮一次都没收到结束原因，流是被关掉的而不是说完的。
  final String finish;

  /// 流怎么结束的：`done`（见到 [DONE]）/ `eof`（没有结束帧就断了）/
  /// `buffer`（非流式）/ `error`。
  final String streamEnd;

  /// SSE 帧数。配合 [outputTokens] 看：帧很少 + 输出很多，说明是长帧；
  /// 帧很多但都是空 delta，说明上游在空转。
  final int frames;

  /// 截断原因（见 `stream_diag.dart` 的 [StreamDiag.cutReason]）。
  /// 空 = 看起来完整。这一列是排查「莫名短」的唯一入口。
  final String cut;

  /// 调用发生的时间（epoch 秒）。
  ///
  /// 以前只在 `toJson()` 里临时取 `_now()`，对象本身不带 —— 于是谁想按时间
  /// 把「一次运行的 token」对上「这一段账本」，只能重读文件再猜。
  /// 运行轨迹给老 run 补 token 就靠它。
  final double ts;

  Map<String, Object?> toJson() => {
        'ts': ts > 0 ? ts : _now(),
        'book': bookId,
        'purpose': purpose,
        'provider': provider,
        'model': model,
        'ms': ms,
        'in': inputTokens,
        'out': outputTokens,
        'cached': cachedTokens,
        if (creditsUsed != null) 'credits': creditsUsed,
        'ok': ok,
        if (error.isNotEmpty) 'error': error,
        if (finish.isNotEmpty) 'finish': finish,
        if (streamEnd.isNotEmpty) 'end': streamEnd,
        if (frames > 0) 'frames': frames,
        if (cut.isNotEmpty) 'cut': cut,
      };

  factory CallRecord.fromJson(Map<String, Object?> j) => CallRecord(
        bookId: '${j['book'] ?? ''}',
        purpose: '${j['purpose'] ?? ''}',
        provider: '${j['provider'] ?? ''}',
        model: '${j['model'] ?? ''}',
        ms: (j['ms'] as num?)?.toInt() ?? 0,
        inputTokens: (j['in'] as num?)?.toInt() ?? 0,
        outputTokens: (j['out'] as num?)?.toInt() ?? 0,
        cachedTokens: (j['cached'] as num?)?.toInt() ?? 0,
        creditsUsed: (j['credits'] as num?)?.toDouble(),
        ok: j['ok'] != false,
        error: '${j['error'] ?? ''}',
        finish: '${j['finish'] ?? ''}',
        streamEnd: '${j['end'] ?? ''}',
        frames: (j['frames'] as num?)?.toInt() ?? 0,
        cut: '${j['cut'] ?? ''}',
        ts: (j['ts'] as num?)?.toDouble() ?? 0,
      );
}

/// 用量账本：一行一次调用，只追加。按书过滤时扫全表 —— 目前量级（万行）足够。
class UsageLog {
  UsageLog(this.path);

  final String path;

  int _count = -1;

  /// 追加一条，返回它的编号（1 起）—— 积分账本用这个号把「调用」和「花了多少」连起来。
  int append(CallRecord record) {
    if (_count < 0) _count = all().length;
    final file = File(path)..parent.createSync(recursive: true);
    final raf = file.openSync(mode: FileMode.append);
    try {
      raf.writeFromSync(utf8.encode('${jsonEncode(record.toJson())}\n'));
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
    return ++_count;
  }

  List<CallRecord> all({String? bookId}) {
    final file = File(path);
    if (!file.existsSync()) return const [];
    final out = <CallRecord>[];
    for (final line in const LineSplitter().convert(file.readAsStringSync())) {
      if (line.trim().isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is! Map) continue;
        final rec = CallRecord.fromJson(v.map((k, x) => MapEntry('$k', x)));
        if (bookId == null || rec.bookId == bookId) out.add(rec);
      } on FormatException {
        continue;                          // 半行（断电）跳过
      }
    }
    return out;
  }

  /// 汇总：调用次数 / token / 积分，可按书过滤。
  Map<String, Object?> summary({String? bookId}) {
    final rows = all(bookId: bookId);
    var inTok = 0;
    var outTok = 0;
    var cached = 0;
    var credits = 0.0;
    var failed = 0;
    for (final r in rows) {
      inTok += r.inputTokens;
      outTok += r.outputTokens;
      cached += r.cachedTokens;
      credits += r.creditsUsed ?? 0;
      if (!r.ok) failed++;
    }
    // 按模型聚合：界面「用量明细」那张表读的就是这个字段。
    //
    // Dart 引擎以前只给合计、不给 `by_model`，于是弹窗里永远写着
    // 「还没有用量记录」，而头顶的合计数是对的 —— 看着像统计坏了，
    // 其实只是少了一路数据。provider 与 model 一起做键：
    // 不同渠道可能有同名模型（本地 7B / 云端 7B）。
    final byModel = <String, Map<String, Object?>>{};
    for (final r in rows) {
      final key = '${r.provider}\u0000${r.model}';
      final m = byModel.putIfAbsent(
        key,
        () => <String, Object?>{
          'provider': r.provider,
          'model': r.model.isEmpty ? '(未知)' : r.model,
          'inp': 0,
          'outp': 0,
          'cached': 0,
          'calls': 0,
        },
      );
      m['inp'] = (m['inp'] as int) + r.inputTokens;
      m['outp'] = (m['outp'] as int) + r.outputTokens;
      m['cached'] = (m['cached'] as int) + r.cachedTokens;
      m['calls'] = (m['calls'] as int) + 1;
    }
    final byModelRows = byModel.values.toList()
      ..sort((a, b) => (b['calls'] as int).compareTo(a['calls'] as int));

    return {
      'calls': rows.length,
      'failed': failed,
      'input_tokens': inTok,
      'output_tokens': outTok,
      'cached_tokens': cached,
      'credits_used': double.parse(credits.toStringAsFixed(2)),
      'by_model': byModelRows,
      // 同时给一份合计对象：界面底部那三格读的是它。
      // 扁平字段保留，别处（导出、测试）还在用。
      'total': {
        'inp': inTok,
        'outp': outTok,
        'cached': cached,
        'calls': rows.length,
      },
    };
  }
}
