/// 配音相关文件的读写：配音表、段落清单、进度。
///
/// 全部放在 `<书>/audio/` 下，跟着书走 —— 读者拿到的是一本完整的书，
/// 不是「书在 A 目录、音频在 App 私有目录」这种拆开的半成品。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'store_api.dart';
import 'tts_voice.dart';

String projectAudioDir(StoreApi store, String pid) =>
    joinPath([store.root, pid, 'audio']);

String chapterAudioDir(StoreApi store, String pid, String cid) =>
    joinPath([projectAudioDir(store, pid), cid]);

String castPathFor(StoreApi store, String pid) =>
    joinPath([projectAudioDir(store, pid), 'cast.json']);

String manifestPathFor(StoreApi store, String pid, String cid) =>
    joinPath([chapterAudioDir(store, pid, cid), 'manifest.json']);

String progressPathFor(StoreApi store, String pid, String cid) =>
    joinPath([chapterAudioDir(store, pid, cid), 'progress.json']);

TtsCast loadCast(StoreApi store, String pid) {
  final f = File(castPathFor(store, pid));
  if (!f.existsSync()) {
    return TtsCast(narrator: VoiceAssignment(voice: ''), unknown: VoiceAssignment(voice: ''));
  }
  try {
    final data = jsonDecode(f.readAsStringSync());
    if (data is! Map) throw const FormatException('cast.json 不是对象');
    return TtsCast.fromJson(data.cast<String, Object?>());
  } catch (_) {
    // 写坏了不能静默变成"没配" —— 调用方会按默认重建并覆盖，
    // 所以先把坏文件挪开，用户还能找回自己的设定。
    try {
      f.renameSync('${f.path}.broken-${DateTime.now().millisecondsSinceEpoch}');
    } catch (_) {}
    return TtsCast(narrator: VoiceAssignment(voice: ''), unknown: VoiceAssignment(voice: ''));
  }
}

void saveCast(StoreApi store, String pid, TtsCast cast) {
  _writeJson(castPathFor(store, pid), cast.toJson());
}

class TtsSegmentState {
  TtsSegmentState({
    required this.index,
    required this.hash,
    required this.kind,
    required this.speaker,
    required this.text,
    required this.start,
    required this.end,
    this.file = '',
    this.dur = 0,
    this.status = 'pending',
    this.error = '',
    this.voice = '',
    this.ttsText = '',
    this.speed = 0,
  });

  final int index;
  final String hash;
  final String kind;
  final String speaker;
  final String text;
  final int start;
  final int end;
  String file;
  double dur;
  String status; // pending / ok / error / skipped
  String error;

  /// 段级覆盖：只影响这一段，不动角色表。
  ///
  /// 为什么需要它：同一句台词，有时只是"这句想换个声音试试"，
  /// 有时"这几个数字要读成中文"。改角色表会波及全书，改正文会动稿子 ——
  /// 两者都不该为一个字的发音服务。
  String voice;
  String ttsText;
  double speed;

  Map<String, Object?> toJson() => {
        'index': index,
        'hash': hash,
        'kind': kind,
        'speaker': speaker,
        'text': text,
        'start': start,
        'end': end,
        'file': file,
        'dur': dur,
        'status': status,
        if (error.isNotEmpty) 'error': error,
        if (voice.isNotEmpty) 'voice': voice,
        if (ttsText.isNotEmpty) 'tts_text': ttsText,
        if (speed > 0) 'speed': speed,
      };

  static TtsSegmentState fromJson(Map<String, Object?> j) => TtsSegmentState(
        index: _int(j['index']),
        hash: '${j['hash'] ?? ''}',
        kind: '${j['kind'] ?? 'narration'}',
        speaker: '${j['speaker'] ?? '旁白'}',
        text: '${j['text'] ?? ''}',
        start: _int(j['start']),
        end: _int(j['end']),
        file: '${j['file'] ?? ''}',
        dur: _double(j['dur']),
        status: '${j['status'] ?? 'pending'}',
        error: '${j['error'] ?? ''}',
        voice: '${j['voice'] ?? ''}',
        ttsText: '${j['tts_text'] ?? ''}',
        speed: _double(j['speed']),
      );
}

class TtsManifest {
  TtsManifest({
    required this.chapterId,
    this.sourceHash = '',
    this.castHash = '',
    this.audio = '',
    this.duration = 0,
    this.updated = 0,
    List<TtsSegmentState>? segments,
  }) : segments = segments ?? [];

  final String chapterId;
  String sourceHash;
  String castHash;
  String audio;
  double duration;
  int updated;
  final List<TtsSegmentState> segments;

  Map<String, Object?> toJson() => {
        'version': 1,
        'chapter_id': chapterId,
        'source_hash': sourceHash,
        'cast_hash': castHash,
        'audio': audio,
        'duration': duration,
        'updated': updated,
        'segments': [for (final s in segments) s.toJson()],
      };

  static TtsManifest? load(StoreApi store, String pid, String cid) {
    final f = File(manifestPathFor(store, pid, cid));
    if (!f.existsSync()) return null;
    try {
      final data = jsonDecode(f.readAsStringSync());
      if (data is! Map) return null;
      final segs = (data['segments'] as List?) ?? const [];
      return TtsManifest(
        chapterId: '${data['chapter_id'] ?? cid}',
        sourceHash: '${data['source_hash'] ?? ''}',
        castHash: '${data['cast_hash'] ?? ''}',
        audio: '${data['audio'] ?? ''}',
        duration: _double(data['duration']),
        updated: _int(data['updated']),
        segments: [
          for (final s in segs)
            if (s is Map) TtsSegmentState.fromJson(s.cast<String, Object?>()),
        ],
      );
    } catch (_) {
      return null;
    }
  }

  void save(StoreApi store, String pid) {
    updated = DateTime.now().millisecondsSinceEpoch;
    _writeJson(manifestPathFor(store, pid, chapterId), toJson());
  }
}

Map<String, Object?> readProgress(StoreApi store, String pid, String cid) {
  final f = File(progressPathFor(store, pid, cid));
  if (!f.existsSync()) return const {'running': false, 'phase': 'idle'};
  try {
    final data = jsonDecode(f.readAsStringSync());
    if (data is Map) return data.cast<String, Object?>();
  } catch (_) {}
  return const {'running': false, 'phase': 'idle'};
}

void writeProgress(StoreApi store, String pid, String cid, Map<String, Object?> p) {
  p['updated'] = DateTime.now().millisecondsSinceEpoch;
  _writeJson(progressPathFor(store, pid, cid), p);
}

/// 唯一的写法：同目录临时名 → fsync → rename。
/// 直接 writeAsString 的话，合成到一半断电会留下半截 json，
/// 下次打开这一章就是「音频全丢」 —— 而 mp3 其实还在。
void _writeJson(String path, Object data) {
  final f = File(path);
  Directory(f.parent.path).createSync(recursive: true);
  final tmp = File('${f.path}.tmp');
  tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data), flush: true);
  tmp.renameSync(f.path);
}

int _int(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;

double _double(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
