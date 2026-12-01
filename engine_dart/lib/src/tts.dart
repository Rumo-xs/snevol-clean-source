/// 有声小说合成服务：切句 → 分配音色 → 逐段云合成 → ffmpeg 拼接。
///
/// 三条设计原则，都是为了「不要一次失败就全章白跑」：
/// 1. **逐段缓存**：每段一个 mp3，键是文本 hash。改一段只重合成一段。
/// 2. **失败不中断**：某段上游 429，其余段继续；界面标红那一段单独重试。
/// 3. **进度落盘**：`progress.json` 每秒写一次。引擎崩了、App 关了，
///    重开还能看到"上次合到 37/120"，而不是从零再来。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'llm.dart';
import 'models.dart';
import 'paths.dart';
import 'sha1.dart';
import 'store_api.dart';
import 'tts_backend.dart';
import 'tts_cloud.dart';
import 'tts_ffmpeg.dart';
import 'tts_script.dart';
import 'tts_store.dart';
import 'tts_voice.dart';

class TtsService {
  TtsService({required this.store, required this.registry});

  final StoreApi store;
  final Registry registry;

  /// 正在合成的章节（`pid:cid`）。防重复点击，也用于状态接口。
  final Set<String> _running = {};

  /// 正在跑整本的书。整本要串行：同时跑多章会把上游打到限流，
  /// 而且用户看到的进度会跳来跳去。
  final Set<String> _bookRunning = {};

  static const int concurrency = 3;

  FfmpegTools get tools => locateFfmpeg();

  // ---------------- 目录与配音表 ----------------

  String audioDir(String pid) => projectAudioDir(store, pid);

  String chapterDir(String pid, String cid) => chapterAudioDir(store, pid, cid);

  /// 全部音色：厂商声明的 + 克隆 + 内置兜底 + 用户自定义。
  ///
  /// 顺序有意义：声明的排在前面（那是这家真正支持的），克隆次之，
  /// 内置只作兜底 —— 不能让过时的硬编码音色盖住厂商刚改过的列表。
  List<TtsVoice> voices() {
    final out = <TtsVoice>[];
    final seen = <String>{};
    for (final b in backends()) {
      for (final t in _voicesOf(b)) {
        if (seen.add(t.key)) out.add(t);
      }
    }
    for (final v in [...builtinVoices, ...VoiceStore.load()]) {
      if (seen.add(v.key)) out.add(v);
    }
    return out;
  }

  List<TtsVoice> voicesFor(String provider, String model) {
    final b = _backendById(provider);
    if (b != null) {
      final list = _voicesOf(b);
      final hit = [
        for (final v in list)
          if ((provider.isEmpty || v.provider == provider) &&
              (model.isEmpty || v.model == model || v.model.isEmpty))
            v
      ];
      if (hit.isNotEmpty) return hit;
    }
    final list = voices().where((v) =>
        (provider.isEmpty || v.provider == provider) &&
        (model.isEmpty || v.model == model || v.model.isEmpty));
    final out = list.toList();
    if (out.isNotEmpty) return out;
    // 厂商没内置音色：给一份"同厂商任意 voice"的占位，让用户自己填。
    return [
      TtsVoice(
        provider: provider,
        model: model,
        voice: '',
        label: '自定义 voice',
        gender: 'neutral',
        builtin: false,
      ),
    ];
  }

  List<TtsBackend> backends() => TtsCatalog.backends(registry);

  TtsBackend? _backendById(String id) {
    for (final b in backends()) {
      if (b.providerId == id) return b;
    }
    return null;
  }

  List<TtsVoice> _voicesOf(TtsBackend b) {
    final out = <TtsVoice>[];
    for (final m in b.models) {
      for (final v in m.voices) {
        out.add(TtsVoice(
          provider: b.providerId,
          model: m.id,
          voice: v.id,
          label: v.label,
          gender: v.gender,
        ));
      }
    }
    // 克隆音色挂在「需要参考样本」的模型下
    final cloneModel = b.models.where((m) => m.requiresSample).firstOrNull;
    if (cloneModel != null) {
      for (final c in TtsCatalog.clones()) {
        out.add(TtsVoice(
          provider: b.providerId,
          model: cloneModel.id,
          voice: c.id,
          label: '克隆 · ${c.name}',
          gender: 'neutral',
          builtin: false,
        ));
      }
    }
    return out;
  }

  TtsCast ensureCast(String pid) {
    var cast = loadCast(store, pid);
    if (cast.configured && cast.narrator.voice.isNotEmpty) return cast;

    // 优先级：书里的 cast > 全局 TTS 设置 > 自动挑一家有 key 的
    final settings = TtsCatalog.loadSettings();
    TtsBackend? backend;
    TtsModelSpec? model;
    if (settings.configured) {
      backend = _backendById(settings.provider);
      model = backend?.model(settings.model);
      if (model == null) backend = null;
    }
    backend ??= defaultBackend();
    model ??= (backend == null || backend.models.isEmpty) ? null : backend.models.first;

    final provider = backend?.providerId ?? '';
    final modelId = model?.id ?? '';
    final list = backend == null ? <TtsVoice>[] : _voicesOf(backend);
    final usable = list.where((v) => v.voice.isNotEmpty).toList();
    final chosen = settings.voice.isNotEmpty ? settings.voice : (usable.isEmpty ? '' : usable.first.voice);

    cast = TtsCast(
      provider: provider,
      model: modelId,
      narrator: VoiceAssignment(voice: chosen, speed: settings.speed),
      unknown: VoiceAssignment(
        voice: _secondVoice(usable, chosen),
        speed: settings.speed,
      ),
    );
    final people = _people(store.get(pid));
    // 旁白与「未知」先占掉两个声音，角色别再撞上 —— 旁白一开口
    // 和主角同一个音色，听众会直接懵。
    cast.autoAssign(people, usable, avoid: {
      cast.narrator.voice,
      cast.unknown.voice,
    });
    saveCast(store, pid, cast);
    return cast;
  }

  String _secondVoice(List<TtsVoice> all, String except) {
    for (final v in all) {
      if (v.voice != except && !v.voice.startsWith('clone:')) return v.voice;
    }
    return except;
  }

  void saveCastFor(String pid, Map<String, Object?> json) {
    final cast = TtsCast.fromJson(json);
    saveCast(store, pid, cast);
  }

  /// 默认后端：优先有密钥的；都没有就返回第一家（状态里会提示"还没配密钥"）。
  TtsBackend? defaultBackend() {
    final all = backends().where((b) => b.models.isNotEmpty).toList();
    for (final b in all) {
      if (b.hasKey) return b;
    }
    return all.isEmpty ? null : all.first;
  }

  /// 一次合成能用几路并发。声音克隆在上游只有 1 路 ——
  /// 超了会互相踢掉，表现是"时不时有一段失败"，很难查。
  int concurrencyOf(TtsCast cast) {
    final b = _backendById(cast.provider);
    final m = b?.model(cast.model);
    var n = m?.concurrency ?? 3;
    final usesClone = cast.narrator.voice.startsWith('clone:') ||
        cast.unknown.voice.startsWith('clone:') ||
        cast.characters.values.any((v) => v.voice.startsWith('clone:'));
    if (usesClone) n = 1;
    return n.clamp(1, 6).toInt();
  }

  Map<String, Object?> status() {
    final t = tools;
    final ready = [
      for (final b in backends())
        if (b.hasKey) {'id': b.providerId, 'label': b.label}
    ];
    return {
      'ok': true,
      'ffmpeg': t.toJson(),
      'providers': ready,
      'backends': [for (final b in backends()) b.toJson()],
      'settings': TtsCatalog.loadSettings().toJson(),
      'clones': [for (final c in TtsCatalog.clones()) c.toJson()],
      'voices': [for (final v in voices()) v.toJson()],
      'concurrency': concurrency,
    };
  }

  // ---------------- 整本 ----------------

  String _bookProgressPath(String pid) => joinPath([audioDir(pid), 'book-progress.json']);

  Map<String, Object?> bookProgress(String pid) {
    final f = File(_bookProgressPath(pid));
    if (!f.existsSync()) return const {'running': false, 'phase': 'idle'};
    try {
      final data = jsonDecode(f.readAsStringSync());
      if (data is Map) return data.cast<String, Object?>();
    } catch (_) {}
    return const {'running': false, 'phase': 'idle'};
  }

  /// 整本串行合成。工具层只调这一个：让 Agent「把这本书做成有声书」
  /// 不需要自己循环一百次、也不需要知道每章什么时候跑完。
  Map<String, Object?> startBook(
    String pid, {
    int from = 0,
    int to = 0,
    bool force = false,
  }) {
    final project = store.get(pid);
    if (project == null) throw ArgumentError('项目不存在');
    if (_bookRunning.contains(pid)) {
      return {'ok': false, 'code': 'busy', 'message': '整本正在合成中'};
    }
    final all = project.ordered();
    final picked = <Chapter>[];
    for (var i = 0; i < all.length; i++) {
      final n = i + 1; // 对外用 1 起的序号，和界面上的章节顺序一致
      if (from > 0 && n < from) continue;
      if (to > 0 && n > to) continue;
      picked.add(all[i]);
    }
    if (picked.isEmpty) {
      return {'ok': false, 'code': 'empty', 'message': '这个范围里没有章节'};
    }
    _bookRunning.add(pid);
    unawaited(_runBook(pid, picked, force));
    return {
      'ok': true,
      'total': picked.length,
      'first': picked.first.id,
      'last': picked.last.id,
    };
  }

  void _writeBook(String pid, Map<String, Object?> data) {
    final f = File(_bookProgressPath(pid));
    Directory(f.parent.path).createSync(recursive: true);
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(jsonEncode({...data, 'updated': DateTime.now().millisecondsSinceEpoch}),
        flush: true);
    tmp.renameSync(f.path);
  }

  Future<void> _runBook(String pid, List<Chapter> chapters, bool force) async {
    var done = 0;
    var failed = 0;
    final started = DateTime.now().millisecondsSinceEpoch;
    try {
      for (final ch in chapters) {
        _writeBook(pid, {
          'running': true,
          'phase': 'chapter',
          'done': done,
          'total': chapters.length,
          'current': ch.id,
          'title': ch.display,
          'failed': failed,
          'started': started,
        });
        final r = startChapter(pid, ch.id, force: force);
        if (r['ok'] != true) {
          failed++;
          done++;
          continue;
        }
        // 等这一章真的结束再开下一章。轮询间隔 500ms：
        // 一章几十秒，这个频率不会给引擎添负担。
        final key = '$pid:${ch.id}';
        while (true) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          final prog = readProgress(store, pid, ch.id);
          if (prog['running'] != true && !_running.contains(key)) break;
        }
        final m = TtsManifest.load(store, pid, ch.id);
        if (m == null || m.segments.any((s) => s.status == 'error')) failed++;
        done++;
        _writeBook(pid, {
          'running': true,
          'phase': 'chapter',
          'done': done,
          'total': chapters.length,
          'current': ch.id,
          'title': ch.display,
          'failed': failed,
          'started': started,
        });
      }
      _writeBook(pid, {
        'running': false,
        'phase': failed == 0 ? 'done' : 'partial',
        'done': done,
        'total': chapters.length,
        'failed': failed,
        'started': started,
      });
    } catch (e) {
      _writeBook(pid, {
        'running': false,
        'phase': 'error',
        'done': done,
        'total': chapters.length,
        'failed': failed,
        'message': '$e',
      });
    } finally {
      _bookRunning.remove(pid);
    }
  }

  // ---------------- 章节状态 ----------------

  Map<String, Object?> chapterState(String pid, String cid) {
    final text = store.readChapter(pid, cid);
    final sourceHash = _hash(text);
    final manifest = TtsManifest.load(store, pid, cid);
    final progress = readProgress(store, pid, cid);
    final cast = ensureCast(pid);
    return {
      'chapter_id': cid,
      'source_hash': sourceHash,
      'stale': manifest != null && manifest.sourceHash.isNotEmpty && manifest.sourceHash != sourceHash,
      'audio': manifest == null ? '' : _absAudio(pid, cid, manifest.audio),
      'duration': manifest?.duration ?? 0,
      'updated': manifest?.updated ?? 0,
      'segments': [for (final s in (manifest?.segments ?? <TtsSegmentState>[])) _segJson(pid, cid, s)],
      'progress': progress,
      'running': _running.contains('$pid:$cid'),
      'cast': cast.toJson(),
      'ffmpeg': tools.toJson(),
      'chars': text.replaceAll(RegExp(r'\s'), '').length,
    };
  }

  /// 只解析不合成：让用户在花钱之前先看清「哪句算旁白、哪句是谁说的」。
  /// 归属错了，改角色名或角色性别比事后重配一遍便宜得多。
  Map<String, Object?> script(String pid, String cid) {
    final text = store.readChapter(pid, cid);
    final segs = parseSpeech(text, characters: _names(store.get(pid)));
    final speakers = <String, int>{};
    for (final s in segs) {
      speakers[s.speaker] = (speakers[s.speaker] ?? 0) + 1;
    }
    return {
      'chapter_id': cid,
      'segments': [for (final s in segs) s.toJson()],
      'speakers': [
        for (final e in speakers.entries)
          {'name': e.key, 'count': e.value, 'kind': e.key == '旁白' ? 'narration' : 'dialogue'}
      ],
      'chars': segs.fold<int>(0, (a, s) => a + s.chars),
      'cast': ensureCast(pid).toJson(),
    };
  }

  Map<String, Object?> _segJson(String pid, String cid, TtsSegmentState s) {
    final path = s.file.isEmpty ? '' : joinPath([chapterDir(pid, cid), s.file]);
    return {
      ...s.toJson(),
      'path': s.status == 'ok' && File(path).existsSync() ? path : '',
    };
  }

  // ---------------- 合成 ----------------

  Map<String, Object?> startChapter(String pid, String cid, {bool force = false}) {
    final project = store.get(pid);
    if (project == null) throw ArgumentError('项目不存在');
    final key = '$pid:$cid';
    if (_running.contains(key)) {
      return {'ok': false, 'code': 'busy', 'message': '这一章正在合成中'};
    }
    final text = store.readChapter(pid, cid);
    if (text.trim().isEmpty) {
      return {'ok': false, 'code': 'empty', 'message': '这一章还没有正文'};
    }
    final cast = ensureCast(pid);
    if (cast.narrator.voice.isEmpty) {
      return {
        'ok': false,
        'code': 'no_voice',
        'message': '还没有可用的音色：先在「音色」里选一个，或给厂商配上密钥',
      };
    }
    final parsed = parseSpeech(text, characters: _names(project));
    _running.add(key);
    unawaited(_run(pid, cid, text, parsed, cast, force));
    return {'ok': true, 'total': parsed.length, 'chars': _chars(parsed), 'running': true};
  }

  Future<void> _run(String pid, String cid, String text, List<SpeechSegment> parsed,
      TtsCast cast, bool force) async {
    final key = '$pid:$cid';
    final dir = chapterDir(pid, cid);
    Directory(dir).createSync(recursive: true);
    final old = TtsManifest.load(store, pid, cid);
    final oldByIndex = {for (final s in old?.segments ?? const []) s.index: s};
    final states = <int, TtsSegmentState>{};
    var done = 0, ok = 0, failed = 0, chars = 0;
    final started = DateTime.now().millisecondsSinceEpoch;

    void report(String phase, {String speaker = '', String message = ''}) {
      writeProgress(store, pid, cid, {
        'running': phase == 'synth' || phase == 'concat',
        'phase': phase,
        'done': done,
        'total': parsed.length,
        'ok': ok,
        'failed': failed,
        'chars': chars,
        'speaker': speaker,
        'message': message,
        'started': started,
      });
    }

    report('synth', message: '准备中');

    try {
      await _pool(parsed, concurrencyOf(cast), (seg) async {
        final prev = oldByIndex[seg.index];
        final file = 's${seg.index.toString().padLeft(4, '0')}.mp3';
        final path = joinPath([dir, file]);

        // 段级覆盖跟着上一版走：整章重配时不能把用户给某一句挑的声音/改的读音冲掉
        final useVoice = prev?.voice ?? '';
        final useText = (prev?.ttsText.isNotEmpty ?? false) ? prev!.ttsText : seg.text;
        final useSpeed = prev?.speed ?? 0.0;
        // hash 必须把覆盖算进去，否则改了读音还会命中旧音频
        final hash = _hash('$useText|$useVoice|$useSpeed');

        final state = TtsSegmentState(
          index: seg.index,
          hash: hash,
          kind: seg.kind.name,
          speaker: seg.speaker,
          text: seg.text,
          start: seg.start,
          end: seg.end,
          file: file,
          voice: useVoice,
          ttsText: prev?.ttsText ?? '',
          speed: useSpeed,
        );
        chars += seg.chars;
        states[seg.index] = state;

        final cached = !force &&
            prev != null &&
            prev.hash == hash &&
            prev.status == 'ok' &&
            File(path).existsSync();
        if (cached) {
          state
            ..status = 'ok'
            ..dur = prev.dur;
          done++;
          ok++;
          report('synth', speaker: seg.speaker);
          return;
        }

        final a = useVoice.isEmpty
            ? _assignmentFor(pid, cast, seg.speaker)
            : _makeAssign(cast, cast.model, useVoice, useSpeed > 0 ? useSpeed : 1.0);
        if (a == null) {
          state
            ..status = 'error'
            ..error = '没有可用音色';
          done++;
          failed++;
          report('synth', speaker: seg.speaker);
          return;
        }
        try {
          final audio = await synthCloud(
            registry: registry,
            providerId: a.provider,
            model: a.model,
            voice: a.voice,
            text: useText,
            speed: a.speed,
            voicePrompt: a.prompt,
            protocol: a.protocol,
          );
          File(path).writeAsBytesSync(audio.bytes, flush: true);
          state
            ..status = 'ok'
            ..dur = await probeDuration(path);
          ok++;
        } on TtsError catch (e) {
          state
            ..status = 'error'
            ..error = e.message;
          failed++;
        } catch (e) {
          state
            ..status = 'error'
            ..error = '$e';
          failed++;
        }
        done++;
        report('synth', speaker: seg.speaker);
      });

      // 拼接：失败段不参与，宁可少一段也不要整章没有文件。
      final okFiles = [
        for (final seg in parsed)
          if (states[seg.index]?.status == 'ok')
            joinPath([dir, states[seg.index]!.file])
      ];
      var chapterAudio = '';
      var duration = 0.0;
      if (okFiles.isNotEmpty && tools.hasFfmpeg) {
        report('concat', message: '正在拼接 ${okFiles.length} 段');
        final out = joinPath([dir, 'chapter.mp3']);
        final r = await concatAudio(okFiles, out);
        if (r.ok) {
          chapterAudio = 'chapter.mp3';
          duration = await probeDuration(out);
        }
      }

      TtsManifest(
        chapterId: cid,
        sourceHash: _hash(text),
        castHash: _hash(jsonEncode(cast.toJson())),
        audio: chapterAudio,
        duration: duration,
        segments: [for (var i = 0; i < parsed.length; i++) if (states[i] != null) states[i]!],
      )..save(store, pid);

      report(failed == 0 ? 'done' : 'partial',
          message: failed == 0 ? '完成' : '$failed 段失败，可单独重试');
      // 清掉 running 标记后，前端轮询会看到 running:false
      _running.remove(key);
      _finalize(pid, cid);
    } catch (e) {
      report('error', message: '$e');
      _running.remove(key);
    }
  }

  void _finalize(String pid, String cid) {
    final p = readProgress(store, pid, cid);
    p['running'] = false;
    writeProgress(store, pid, cid, p);
  }

  _Assign? _assignmentFor(String pid, TtsCast cast, String speaker) {
    final a = cast.forSpeaker(speaker);
    if (a != null && a.voice.isNotEmpty) {
      return _makeAssign(
        cast,
        a.model.isEmpty ? cast.model : a.model,
        a.voice,
        a.speed,
        provider: a.provider.isEmpty ? cast.provider : a.provider,
      );
    }
    if (speaker == '旁白' || speaker == '未知') {
      if (cast.narrator.voice.isEmpty) return null;
      return _makeAssign(cast, cast.model, cast.narrator.voice, cast.narrator.speed);
    }
    // 新角色：按性别挑一个还没被占用的音色，立刻写回配音表 ——
    // 这样下一次合成不用重新分配，用户在界面上也能看到它被分到了谁。
    final project = store.get(pid);
    final gender = _genderOf(project, speaker);
    final pool = voicesFor(cast.provider, cast.model)
        .where((v) => v.voice.isNotEmpty && (gender.isEmpty || v.gender == gender))
        .toList();
    final used = cast.characters.values.map((e) => e.voice).toSet();
    final pick = pool.where((v) => !used.contains(v.voice)).firstOrNull ??
        pool.firstOrNull ??
        voicesFor(cast.provider, cast.model).firstOrNull;
    if (pick == null || pick.voice.isEmpty) return null;
    cast.characters[speaker] = VoiceAssignment(voice: pick.voice);
    saveCast(store, pid, cast);
    return _makeAssign(cast, cast.model, pick.voice, 1.0);
  }

  /// 把一个「音色 id」翻成一次请求要用的参数。
  ///
  /// 克隆音色在这里展开成 base64：参考音频可能几 MB，
  /// 每个段落都读一次盘 + 编码一次是浪费，但换来的是"不用管上游缓存"。
  /// 一章通常只有几十段，这个开销可以接受。
  _Assign _makeAssign(TtsCast cast, String model, String voice, double speed,
      {String provider = ''}) {
    final pid = provider.isEmpty ? cast.provider : provider;
    final b = _backendById(pid);
    final protocol = b?.protocol ?? 'openai-speech';
    final settings = TtsCatalog.loadSettings();
    var useModel = model;
    var useVoice = voice;
    var prompt = '';

    if (voice.startsWith('clone:')) {
      final name = voice.substring('clone:'.length);
      final c = TtsCatalog.clone(name);
      if (c == null) {
        throw ArgumentError('克隆音色「$name」找不到参考音频，可能在设置里被删了');
      }
      final sampleModel = b?.models.where((m) => m.requiresSample).firstOrNull;
      if (sampleModel == null) {
        throw ArgumentError('${b?.label ?? pid} 不支持声音克隆');
      }
      useModel = sampleModel.id;
      useVoice = base64Encode(File(c.file).readAsBytesSync());
    } else {
      final m = b?.model(useModel);
      if (m != null && m.requiresSample) {
        throw ArgumentError('「${m.label}」需要一段参考音频，请先在设置里上传克隆音色');
      }
      if (m != null && m.requiresPrompt) {
        prompt = settings.voicePrompt.trim();
      }
    }
    return _Assign(
      provider: pid,
      model: useModel,
      voice: useVoice,
      speed: speed,
      protocol: protocol,
      prompt: prompt,
    );
  }

  /// 单段（重）合成，支持**段级覆盖**：只给这一句换音色、改朗读文本、调语速。
  ///
  /// 三个参数都留空就是"原样重试"（失败段用的就是这条）。
  /// 覆盖会写进 manifest 的段记录里：整章重配时会沿用它，
  /// 不会把用户单独挑过的声音冲掉。
  Future<Map<String, Object?>> runSegment(
    String pid,
    String cid,
    int index, {
    String voice = '',
    String ttsText = '',
    double speed = 0,
    bool clearVoice = false,
    bool clearText = false,
  }) async {
    final text = store.readChapter(pid, cid);
    final parsed = parseSpeech(text, characters: _names(store.get(pid)));
    if (index < 0 || index >= parsed.length) {
      return {'ok': false, 'message': '第 $index 段不存在（正文可能改过了）'};
    }
    final seg = parsed[index];
    final cast = ensureCast(pid);

    // 旧记录里的覆盖先接住，再叠加这一次的入参
    final old = TtsManifest.load(store, pid, cid);
    final prev = old?.segments.where((s) => s.index == index).firstOrNull;
    final nextVoice = clearVoice
        ? ''
        : (voice.trim().isNotEmpty ? voice.trim() : (prev?.voice ?? ''));
    final nextText = clearText
        ? ''
        : (ttsText.trim().isNotEmpty ? ttsText.trim() : (prev?.ttsText ?? ''));
    final nextSpeed =
        speed > 0 ? speed.clamp(0.5, 2.0).toDouble() : (prev?.speed ?? 0.0);
    final speak = nextText.isEmpty ? seg.text : nextText;

    final a = nextVoice.isEmpty
        ? _assignmentFor(pid, cast, seg.speaker)
        : _makeAssign(cast, cast.model, nextVoice, nextSpeed > 0 ? nextSpeed : 1.0);
    if (a == null) return {'ok': false, 'message': '这个角色还没有可用音色'};

    final dir = chapterDir(pid, cid);
    Directory(dir).createSync(recursive: true);
    final file = 's${index.toString().padLeft(4, '0')}.mp3';
    final path = joinPath([dir, file]);
    try {
      final audio = await synthCloud(
        registry: registry,
        providerId: a.provider,
        model: a.model,
        voice: a.voice,
        text: speak,
        speed: a.speed,
        voicePrompt: a.prompt,
        protocol: a.protocol,
      );
      File(path).writeAsBytesSync(audio.bytes, flush: true);
      final dur = await probeDuration(path);

      final m = TtsManifest.load(store, pid, cid) ??
          TtsManifest(chapterId: cid, sourceHash: _hash(text));
      final fresh = TtsSegmentState(
        index: index,
        hash: _hash('$speak|$nextVoice|$nextSpeed'),
        kind: seg.kind.name,
        speaker: seg.speaker,
        text: seg.text,
        start: seg.start,
        end: seg.end,
        file: file,
        dur: dur,
        status: 'ok',
        voice: nextVoice,
        ttsText: nextText,
        speed: nextSpeed,
      );
      final at = m.segments.indexWhere((s) => s.index == index);
      if (at >= 0) {
        m.segments[at] = fresh;
      } else {
        m.segments.add(fresh);
        m.segments.sort((x, y) => x.index.compareTo(y.index));
      }
      m.sourceHash = _hash(text);
      m.save(store, pid);
      await _reconcat(pid, cid, m);
      return {'ok': true, 'index': index, 'path': path, 'dur': dur};
    } on TtsError catch (e) {
      return {'ok': false, 'code': e.code, 'message': e.message};
    } catch (e) {
      return {'ok': false, 'message': '$e'};
    }
  }

  /// 把现有的 ok 段重新拼一遍。单段重试后必须做，否则整章文件还是旧的。
  Future<void> _reconcat(String pid, String cid, TtsManifest m) async {
    if (!tools.hasFfmpeg) return;
    final dir = chapterDir(pid, cid);
    final files = [
      for (final s in m.segments)
        if (s.status == 'ok' && File(joinPath([dir, s.file])).existsSync())
          joinPath([dir, s.file])
    ];
    if (files.isEmpty) return;
    final out = joinPath([dir, 'chapter.mp3']);
    final r = await concatAudio(files, out);
    if (r.ok) {
      m.audio = 'chapter.mp3';
      m.duration = await probeDuration(out);
      m.save(store, pid);
    }
  }


  /// 设置页的试听：还没打开任何一本书时也要能听。
  /// 缓存落在 `<home>/tts/preview/`，不往书库里写 `_global` 这种假书。
  Future<Map<String, Object?>> previewGlobal({
    required String provider,
    required String model,
    required String voice,
    required String text,
    String prompt = '',
    double speed = 1.0,
  }) async {
    if (text.trim().isEmpty) return {'ok': false, 'message': '试听文本为空'};
    final b = _backendById(provider);
    if (b == null) return {'ok': false, 'message': '没有这个语音厂商：$provider'};
    var m = model;
    var v = voice;
    var pr = prompt.trim();
    if (v.startsWith('clone:')) {
      final c = TtsCatalog.clone(v.substring('clone:'.length));
      if (c == null) return {'ok': false, 'message': '克隆音色不存在'};
      final sm = b.models.where((x) => x.requiresSample).firstOrNull;
      if (sm == null) return {'ok': false, 'message': '${b.label} 不支持声音克隆'};
      m = sm.id;
      v = base64Encode(File(c.file).readAsBytesSync());
    } else if (pr.isEmpty && (b.model(m)?.requiresPrompt ?? false)) {
      pr = TtsCatalog.loadSettings().voicePrompt.trim();
    }
    final dir = joinPath([Paths.home, 'tts', 'preview']);
    Directory(dir).createSync(recursive: true);
    final file = joinPath([dir, '${_hash('$provider|$m|$v|$speed|$text|$pr')}.mp3']);
    if (File(file).existsSync()) {
      return {'ok': true, 'path': file, 'dur': await probeDuration(file), 'cached': true};
    }
    try {
      final audio = await synthCloud(
        registry: registry,
        providerId: provider,
        model: m,
        voice: v,
        text: text.length > 300 ? text.substring(0, 300) : text,
        speed: speed,
        voicePrompt: pr,
        protocol: b.protocol,
      );
      File(file).writeAsBytesSync(audio.bytes, flush: true);
      return {'ok': true, 'path': file, 'dur': await probeDuration(file)};
    } on TtsError catch (e) {
      return {'ok': false, 'code': e.code, 'message': e.message};
    }
  }

  // ---------------- 试听与导出 ----------------

  Future<Map<String, Object?>> preview(
    String pid, {
    required String text,
    String voice = '',
    String provider = '',
    String model = '',
    double speed = 1.0,
  }) async {
    final cast = ensureCast(pid);
    final p = provider.isEmpty ? cast.provider : provider;
    final m = model.isEmpty ? cast.model : model;
    final v = voice.isEmpty ? cast.narrator.voice : voice;
    if (v.isEmpty) {
      return {'ok': false, 'code': 'no_voice', 'message': '还没有可用的音色'};
    }
    final dir = joinPath([audioDir(pid), 'preview']);
    Directory(dir).createSync(recursive: true);
    final file = joinPath([dir, '${_hash('$p|$m|$v|$speed|$text')}.mp3']);
    if (File(file).existsSync()) {
      return {'ok': true, 'path': file, 'dur': await probeDuration(file), 'cached': true};
    }
    try {
      final audio = await synthCloud(
        registry: registry,
        providerId: p,
        model: m,
        voice: v,
        text: text,
        speed: speed,
        voicePrompt: TtsCatalog.loadSettings().voicePrompt,
        protocol: (_backendById(p)?.protocol ?? 'openai-speech'),
      );
      File(file).writeAsBytesSync(audio.bytes, flush: true);
      return {'ok': true, 'path': file, 'dur': await probeDuration(file)};
    } on TtsError catch (e) {
      return {'ok': false, 'code': e.code, 'message': e.message};
    }
  }

  Future<Map<String, Object?>> exportChapter(String pid, String cid,
      {String format = 'mp3'}) async {
    final m = TtsManifest.load(store, pid, cid);
    if (m == null) return {'ok': false, 'message': '这一章还没合成过'};
    final dir = chapterDir(pid, cid);
    var src = m.audio.isEmpty ? '' : joinPath([dir, m.audio]);
    if (src.isEmpty || !File(src).existsSync()) {
      final files = [
        for (final s in m.segments)
          if (s.status == 'ok' && File(joinPath([dir, s.file])).existsSync())
            joinPath([dir, s.file])
      ];
      if (files.isEmpty) return {'ok': false, 'message': '没有可导出的音频'};
      final out = joinPath([dir, 'chapter.$format']);
      final r = await concatAudio(files, out);
      if (!r.ok) return {'ok': false, 'message': r.brief};
      src = out;
    }
    return {'ok': true, 'path': src};
  }

  Future<Map<String, Object?>> exportBook(String pid, {String format = 'mp3'}) async {
    final project = store.get(pid);
    if (project == null) return {'ok': false, 'message': '项目不存在'};
    final dir = joinPath([audioDir(pid), 'exports']);
    Directory(dir).createSync(recursive: true);
    final files = <String>[];
    final missing = <String>[];
    for (final ch in project.chapters) {
      final m = TtsManifest.load(store, pid, ch.id);
      if (m == null || m.audio.isEmpty) {
        missing.add(ch.display);
        continue;
      }
      final f = joinPath([chapterDir(pid, ch.id), m.audio]);
      if (File(f).existsSync()) files.add(f);
    }
    if (files.isEmpty) {
      return {'ok': false, 'message': '还没有可导出的章节'};
    }
    final safeTitle = project.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final out = joinPath([dir, '$safeTitle.$format']);
    final r = await concatAudio(files, out, gapSeconds: 0.8);
    if (!r.ok) return {'ok': false, 'message': r.brief};
    return {
      'ok': true,
      'path': out,
      'chapters': files.length,
      'missing': missing,
      'duration': await probeDuration(out),
    };
  }

  void deleteChapterAudio(String pid, String cid) {
    final dir = Directory(chapterDir(pid, cid));
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    final key = '$pid:$cid';
    _running.remove(key);
  }

  // ---------------- 小工具 ----------------

  List<String> _names(Project? project) {
    if (project == null) return const [];
    final out = <String>[];
    for (final c in project.characters) {
      final n = c.name.trim();
      if (n.isNotEmpty) out.add(n);
      for (final a in c.aliases) {
        final t = a.trim();
        if (t.isNotEmpty) out.add(t);
      }
    }
    return out;
  }

  List<(String, String)> _people(Project? project) {
    if (project == null) return const [];
    return [
      for (final c in project.characters)
        if (c.name.trim().isNotEmpty) (c.name.trim(), c.gender),
    ];
  }

  String _genderOf(Project? project, String name) {
    if (project == null) return '';
    for (final c in project.characters) {
      if (c.name == name) return c.gender;
      if (c.aliases.contains(name)) return c.gender;
    }
    return '';
  }

  String _absAudio(String pid, String cid, String name) =>
      name.isEmpty ? '' : joinPath([chapterDir(pid, cid), name]);

  int _chars(List<SpeechSegment> segs) => segs.fold(0, (a, s) => a + s.chars);

  String _hash(String s) => sha1Hex(utf8.encode(s));
}

Future<void> _pool<T>(List<T> items, int n, Future<void> Function(T) fn) async {
  if (items.isEmpty) return;
  var cursor = 0;
  final workers = List.generate(math.min(n, items.length), (_) async {
    while (true) {
      final i = cursor++;
      if (i >= items.length) return;
      await fn(items[i]);
    }
  });
  await Future.wait(workers);
}


/// 一次合成请求的完整参数（含协议与克隆展开后的结果）。
class _Assign {
  const _Assign({
    required this.provider,
    required this.model,
    required this.voice,
    required this.speed,
    required this.protocol,
    this.prompt = '',
  });

  final String provider;
  final String model;
  final String voice;
  final double speed;
  final String protocol;
  final String prompt;
}
