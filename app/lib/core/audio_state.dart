/// 有声小说的界面状态。
///
/// 只做三件事：拉状态、发起合成、播音频。真正的判断（怎么切句、谁配谁）
/// 全在引擎里 —— 界面这边一算就会和导出结果不一致。
library;

import 'agent_debug.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'audio_player.dart';
import 'engine_client.dart';

class AudioState extends ChangeNotifier {
  AudioState({required this.client});

  EngineClient client;
  final ClipPlayer player = ClipPlayer();

  String? pid;
  String? cid;

  Map<String, dynamic> status = const {};
  Map<String, dynamic> cast = const {};
  Map<String, dynamic> progress = const {};
  List<Map<String, dynamic>> segments = const [];

  /// 未合成时的切句预览（哪句是旁白、哪句是谁说的）。合成后以 segments 为准。
  List<Map<String, dynamic>> script = const [];
  String chapterAudio = '';
  double chapterDuration = 0;
  int chars = 0;
  bool running = false;
  bool stale = false;
  bool loading = false;
  String? error;

  /// 正在播的段（null = 整章播放或没播）。
  int? playingIndex;

  Timer? _poll;
  int _miss = 0;
  List<int> _queue = const [];
  bool _queueStop = false;

  ClipPlayer get _p => player;

  bool get hasPlayer => player.hasPlayer;

  bool get ffmpegReady => ((status['ffmpeg'] as Map?)?['ready'] == true);

  String get ffplay => '${(status['ffmpeg'] as Map?)?['ffplay'] ?? ''}';

  int get total => segments.isEmpty ? (progress['total'] is num ? (progress['total'] as num).toInt() : 0) : segments.length;

  int get done => segments.where((s) => s['status'] == 'ok').length;

  int get failed => segments.where((s) => s['status'] == 'error').length;

  bool get hasAudio => segments.any((s) => '${s['path'] ?? ''}'.isNotEmpty);

  bool get configured => '${cast['narrator'] is Map ? (cast['narrator'] as Map)['voice'] ?? '' : ''}'.isNotEmpty;

  double get playPosition => _p.position;

  double get playDuration => _p.duration;

  bool get playing => _p.playing;

  Future<void> bind(String? projectId, String? chapterId) async {
    if (pid == projectId && cid == chapterId) return;
    pid = projectId;
    cid = chapterId;
    segments = const [];
    script = const [];
    cast = const {};
    progress = const {};
    chapterAudio = '';
    chapterDuration = 0;
    chars = 0;
    running = false;
    stale = false;
    error = null;
    playingIndex = null;
    _poll?.cancel();
    _poll = null;
    await _p.stop();
    notifyListeners();
    if (projectId == null) return;
    await loadBackend();
    // 快速连点两章时，第一次 bind 的异步结果可能晚到 ——
    // 落到新章节上就是"音频挂错书"。收尾前再确认一次当前目标没变。
    if (pid != projectId || cid != chapterId) return;
    if (chapterId != null) await refresh();
  }

  Future<void> loadBackend() async {
    try {
      status = await client.ttsStatus();
      _p.setBinary(ffplay);
    } catch (e) {
      error = '语音合成状态读取失败：${_msg(e)}';
    }
    notifyListeners();
  }

  Future<void> refresh({bool silent = false}) async {
    final p = pid;
    final c = cid;
    if (p == null || c == null || loading) return;
    loading = true;
    try {
      final st = await client.ttsState(p, c);
      if (pid != p || cid != c) return; // 结果属于上一章，丢掉
      segments = [
        for (final s in (st['segments'] as List? ?? const []))
          if (s is Map) s.cast<String, dynamic>(),
      ];
      if (segments.isEmpty && script.isEmpty) {
        script = await _loadScript(p, c);
      }
      cast = (st['cast'] as Map?)?.cast<String, dynamic>() ?? const {};
      progress = (st['progress'] as Map?)?.cast<String, dynamic>() ?? const {};
      chapterAudio = '${st['audio'] ?? ''}';
      chapterDuration = _d(st['duration']);
      chars = _i(st['chars']);
      running = st['running'] == true || progress['running'] == true;
      stale = st['stale'] == true;
      _miss = 0;
      if (!silent) error = null;
    } catch (e) {
      _miss++;
      // 单次失败不算错：合成时引擎在写文件，偶发超时很正常。
      // 连续三次才报 —— 否则界面一直闪红字，用户以为坏了。
      if (!silent || _miss >= 3) error = '读取配音状态失败：${_msg(e)}';
    } finally {
      loading = false;
    }
    _syncPolling();
    notifyListeners();
  }

  Future<List<Map<String, dynamic>>> _loadScript(String p, String c) async {
    try {
      final sc = await client.ttsScript(p, c);
      return [
        for (final s in (sc['segments'] as List? ?? const []))
          if (s is Map) s.cast<String, dynamic>(),
      ];
    } catch (e) {
      agentTrace('warn', 'refresh 失败：$e');
      return const [];
    }
  }

  /// 工作台打开时强制重看一遍切句（正文可能刚改过）。
  Future<void> reloadScript() async {
    final p = pid;
    final c = cid;
    if (p == null || c == null) return;
    script = await _loadScript(p, c);
    notifyListeners();
  }

  Future<String?> removeChapterAudio() async {
    final p = pid;
    final c = cid;
    if (p == null || c == null) return '还没有打开章节';
    try {
      await client.ttsDelete(p, c);
      segments = const [];
      chapterAudio = '';
      chapterDuration = 0;
      running = false;
      await refresh();
      return null;
    } catch (e) {
      return _msg(e);
    }
  }

  void _syncPolling() {
    if (running) {
      _poll ??= Timer.periodic(const Duration(milliseconds: 1200), (_) {
        refresh(silent: true);
      });
    } else {
      _poll?.cancel();
      _poll = null;
    }
  }

  Future<void> synthesize({bool force = false}) async {
    final p = pid;
    final c = cid;
    if (p == null || c == null) return;
    error = null;
    try {
      final r = await client.ttsRun(p, c, force: force);
      if (r['ok'] != true) {
        error = '${r['message'] ?? '没有开始合成'}';
        notifyListeners();
        return;
      }
      running = true;
      progress = {
        'running': true,
        'phase': 'synth',
        'done': 0,
        'total': _i(r['total']),
        'chars': _i(r['chars']),
      };
      _syncPolling();
      notifyListeners();
    } catch (e) {
      error = '发起合成失败：${_msg(e)}';
      notifyListeners();
    }
  }

  Future<void> retrySegment(
    int index, {
    String voice = '',
    String ttsText = '',
    double speed = 0,
    bool clearVoice = false,
    bool clearText = false,
  }) async {
    final p = pid;
    final c = cid;
    if (p == null || c == null) return;
    try {
      final r = await client.ttsRetrySegment(p, c, index,
          voice: voice, ttsText: ttsText, speed: speed,
          clearVoice: clearVoice, clearText: clearText);
      if (r['ok'] != true) error = '${r['message'] ?? '重试失败'}';
      await refresh(silent: true);
    } catch (e) {
      error = '重试失败：${_msg(e)}';
      notifyListeners();
    }
  }

  Future<void> playSegment(int index) async {
    final seg = _find(index);
    final path = '${seg?['path'] ?? ''}';
    if (path.isEmpty) {
      error = seg == null ? '这一段不在配音表里' : '这一段还没合成';
      notifyListeners();
      return;
    }
    playingIndex = index;
    final ok = await _p.play(path, knownDuration: _d(seg?['dur']));
    if (!ok) {
      error = _p.lastError;
      playingIndex = null;
    }
    notifyListeners();
  }

  /// 播一整个自然段：段落里通常被切成好几句，逐句接着播。
  /// 内联音频点一下就该听完一段，而不是只念最后一句。
  Future<void> playParagraph(int segmentIndex) async {
    final list = paragraphOf(segmentIndex);
    if (list.isEmpty) return;
    final withAudio = [
      for (final i in list)
        if ('${_find(i)?['path'] ?? ''}'.isNotEmpty) i
    ];
    if (withAudio.isEmpty) {
      error = '这一段还没合成';
      notifyListeners();
      return;
    }
    await _p.stop();
    _queue = withAudio;
    _queueStop = false;
    await _playQueue();
  }

  /// 同一个自然段内的所有段（按 index 升序）。判据：两段之间没有换行。
  List<int> paragraphOf(int index) {
    final rows = segments.isNotEmpty ? segments : script;
    if (rows.isEmpty) return [index];
    final text = _chapterText;
    int startOf(int i) {
      for (final s in rows) {
        if (_i(s['index']) == i) return _i(s['start']);
      }
      return -1;
    }

    final anchor = startOf(index);
    if (anchor < 0 || text.isEmpty) return [index];
    var a = anchor;
    while (a > 0) {
      final prev = text.lastIndexOf('\n', a - 2);
      if (prev < 0) {
        a = 0;
        break;
      }
      // 段落之间是空行或直接换行：往回找到上一个换行就停
      a = prev + 1;
      break;
    }
    var b = anchor;
    while (true) {
      final next = text.indexOf('\n', b);
      if (next < 0) {
        b = text.length;
        break;
      }
      b = next;
      break;
    }
    return [
      for (final s in rows)
        if (_i(s['start']) >= a && _i(s['end']) <= b + 1) _i(s['index'])
    ]..sort();
  }

  /// 正文快照：内联层切段时要和音频段的 offset 对得上。
  /// 由 studio 在构建时喂进来，避免 AudioState 去依赖编辑器 controller。
  String _chapterText = '';

  set chapterText(String v) => _chapterText = v;

  Future<void> _playQueue() async {
    while (_queue.isNotEmpty) {
      final idx = _queue.first;
      _queue = _queue.sublist(1);
      final seg = _find(idx);
      final path = '${seg?['path'] ?? ''}';
      if (path.isEmpty) continue;
      playingIndex = idx;
      notifyListeners();
      final ok = await _p.play(path, knownDuration: _d(seg?['dur']));
      if (!ok) {
        error = _p.lastError;
        break;
      }
      await _p.done;
      if (_queueStop) break;
    }
    playingIndex = null;
    _queue = const [];
    notifyListeners();
  }

  /// 从某一段开始连续播到章末（听审用）。
  ///
  /// 人听一章是"放着走"，不是一句一停 —— 单段试听只适合定声音阶段。
  Future<void> playFrom(int index) async {
    final rows = segments.isNotEmpty ? segments : script;
    final list = [
      for (final s in rows)
        if (_i(s['index']) >= index && '${s['path'] ?? ''}'.isNotEmpty) _i(s['index'])
    ]..sort();
    if (list.isEmpty) {
      error = '这一段之后还没有音频';
      notifyListeners();
      return;
    }
    await _p.stop();
    _queue = list;
    _queueStop = false;
    await _playQueue();
  }

  /// 当前正在播的是第几段（听审时高亮用）。
  int? get currentIndex => playingIndex;

  Future<void> playChapter() async {
    if (chapterAudio.isEmpty) {
      error = hasAudio
          ? '还没有整章文件：装上 ffmpeg 后会自动拼接，或先逐段试听'
          : '这一章还没有配音';
      notifyListeners();
      return;
    }
    playingIndex = null;
    final ok = await _p.play(chapterAudio, knownDuration: chapterDuration);
    if (!ok) error = _p.lastError;
    notifyListeners();
  }

  Future<void> stopPlayback() async {
    _queueStop = true;
    _queue = const [];
    playingIndex = null;
    await _p.stop();
    notifyListeners();
  }

  Future<void> seekChapter(double fraction) async {
    if (chapterAudio.isEmpty || chapterDuration <= 0) return;
    final at = (chapterDuration * fraction.clamp(0.0, 1.0))
        .clamp(0.0, chapterDuration - 0.2)
        .toDouble();
    final ok = await _p.play(chapterAudio, startSeconds: at, knownDuration: chapterDuration);
    if (!ok) error = _p.lastError;
    notifyListeners();
  }

  /// 按角色性别重新分配音色（避开旁白已占的声音）。
  ///
  /// 定声音阶段的"懒人一键"：先给一套能听的，再逐个微调。
  Future<void> autoAssignCast() async {
    final voices = this.voices;
    if (voices.isEmpty) return;
    final next = Map<String, dynamic>.from(cast);
    final chars = Map<String, dynamic>.from((next['characters'] as Map?) ?? const {});
    final used = <String>{
      '${(next['narrator'] as Map?)?['voice'] ?? ''}',
      '${(next['unknown'] as Map?)?['voice'] ?? ''}',
    };
    final project = _projectRef;
    var i = 0;
    for (final key in chars.keys.toList()) {
      final gender = _genderOfIn(project, key.toString());
      final pool = voices
          .where((v) => gender.isEmpty || '${v['gender']}' == gender)
          .toList();
      final list = pool.isEmpty ? voices : pool;
      final pick = list.where((v) => !used.contains('${v['voice']}')).firstOrNull ??
          list[i % list.length];
      used.add('${pick['voice']}');
      chars[key] = {...(chars[key] as Map? ?? {}), 'voice': '${pick['voice']}'};
      i++;
    }
    next['characters'] = chars;
    await saveCast(next);
  }

  /// 角色性别（来自角色卡）。没有角色卡就当空，池子退回全部音色。
  dynamic _projectRef;

  void attachProject(dynamic project) => _projectRef = project;

  String _genderOfIn(dynamic project, String name) {
    if (project == null) return '';
    for (final c in (project.characters as List)) {
      if ('${c.name}' == name) return '${c.gender}';
    }
    return '';
  }

  Future<void> saveCast(Map<String, dynamic> next) async {
    final p = pid;
    if (p == null) return;
    try {
      await client.saveTtsCast(p, next);
      cast = next;
      notifyListeners();
    } catch (e) {
      error = '保存音色失败：${_msg(e)}';
      notifyListeners();
    }
  }

  /// 试听一个音色。返回失败原因（null = 成功）。
  /// 给某个角色试一句：用**正文里他自己的台词**，而不是固定示例句。
  ///
  /// 定声音阶段要判断的是"这个声音念这句台词像不像他"，用通用句子听不出来。
  Future<String?> auditionRole(String speaker) async {
    final p = pid;
    if (p == null) return '还没有打开一本书';
    final rows = segments.isNotEmpty ? segments : script;
    String line = '';
    for (final s in rows) {
      if ('${s['speaker'] ?? ''}' != speaker) continue;
      final t = '${s['text'] ?? ''}'.trim();
      if (t.isNotEmpty) {
        line = t;
        break;
      }
    }
    if (line.isEmpty) {
      line = speaker == '旁白' ? '风从窗缝里钻进来，灯芯晃了一下。' : '$speaker：别急，先把话说清楚。';
    }
    if (line.length > 40) line = line.substring(0, 40);

    final cast = this.cast;
    Object? row;
    if (speaker == '旁白') {
      row = cast['narrator'];
    } else if (speaker == '未知') {
      row = cast['unknown'];
    } else {
      row = ((cast['characters'] as Map?) ?? const {})[speaker];
    }
    final voice = row is Map ? '${row['voice'] ?? ''}' : '';
    final speed = (row is Map && row['speed'] is num) ? (row['speed'] as num).toDouble() : 1.0;
    if (voice.isEmpty) return '这个角色还没有音色';
    return preview(text: line, voice: voice, speed: speed);
  }

  /// 正文改过、与音频对不上的段。
  ///
  /// 按**文本与说话人**比，不按 hash：manifest 的 hash 里混了音色/语速，
  /// 只改声音不该被当成"正文变了"。
  Future<Set<int>> staleIndexes() async {
    final p = pid;
    final c = cid;
    if (p == null || c == null || segments.isEmpty) return const {};
    try {
      final fresh = await client.ttsScript(p, c);
      final rows = [
        for (final s in (fresh['segments'] as List? ?? const []))
          if (s is Map) s.cast<String, dynamic>(),
      ];
      final out = <int>{};
      final byIndex = {for (final s in segments) _i(s['index']): s};
      for (var i = 0; i < rows.length; i++) {
        final old = byIndex[i];
        if (old == null) {
          out.add(i);
          continue;
        }
        if ('${old['text'] ?? ''}' != '${rows[i]['text'] ?? ''}' ||
            '${old['speaker'] ?? ''}' != '${rows[i]['speaker'] ?? ''}') {
          out.add(i);
        }
      }
      return out;
    } catch (e) {
      agentTrace('warn', 'audio_state 失败：$e');
      return const {};
    }
  }

  Future<String?> preview({
    required String text,
    String voice = '',
    String provider = '',
    String model = '',
    double speed = 1.0,
  }) async {
    final p = pid;
    if (p == null) return '还没有打开一本书';
    try {
      final r = await client.ttsPreview(p,
          text: text, voice: voice, provider: provider, model: model, speed: speed);
      if (r['ok'] != true) return '${r['message'] ?? '试听失败'}';
      final path = '${r['path'] ?? ''}';
      if (path.isEmpty) return '引擎没有返回音频路径';
      final ok = await _p.play(path, knownDuration: _d(r['dur']));
      if (!ok) return _p.lastError;
      return null;
    } catch (e) {
      return _msg(e);
    }
  }

  Future<({bool ok, String message})> exportChapter({String format = 'mp3'}) async {
    final p = pid;
    final c = cid;
    if (p == null || c == null) return (ok: false, message: '还没有打开章节');
    try {
      final r = await client.ttsExportChapter(p, c, format: format);
      if (r['ok'] != true) return (ok: false, message: '${r['message'] ?? '导出失败'}');
      return (ok: true, message: '${r['path']}');
    } catch (e) {
      return (ok: false, message: _msg(e));
    }
  }

  Future<({bool ok, String message})> exportBook({String format = 'mp3'}) async {
    final p = pid;
    if (p == null) return (ok: false, message: '还没有打开一本书');
    try {
      final r = await client.ttsExportBook(p, format: format);
      if (r['ok'] != true) return (ok: false, message: '${r['message'] ?? '导出失败'}');
      final miss = (r['missing'] as List?) ?? const [];
      return (
        ok: true,
        message: '${r['path']}'
            '${miss.isEmpty ? '' : '（${miss.length} 章还没配音）'}'
      );
    } catch (e) {
      return (ok: false, message: _msg(e));
    }
  }

  /// 当前后端可用的音色（已按 provider 过滤）。工作台的角色表与段级换音色共用。
  List<Map<String, dynamic>> get voices {
    final all = [
      for (final v in (status['voices'] as List? ?? const []))
        if (v is Map) v.cast<String, dynamic>(),
    ];
    final provider = '${cast['provider'] ?? ''}';
    final same = all.where((v) => '${v['provider']}' == provider).toList();
    final list = same.isEmpty ? all : same;
    return list.where((v) => '${v['voice'] ?? ''}'.isNotEmpty).toList();
  }

  /// 某一段有没有音频（内联层据此决定画不画胶囊）。
  bool segmentHasAudio(int index) => '${_find(index)?['path'] ?? ''}'.isNotEmpty;

  Map<String, dynamic>? _find(int index) {
    for (final s in segments) {
      if (_i(s['index']) == index) return s;
    }
    return null;
  }

  @override
  void dispose() {
    _poll?.cancel();
    player.dispose();
    super.dispose();
  }
}

int _i(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;

double _d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;

String _msg(Object e) {
  final s = '$e';
  return s.startsWith('Exception: ') ? s.substring(11) : s;
}
