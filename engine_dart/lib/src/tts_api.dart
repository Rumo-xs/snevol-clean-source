/// 有声小说的 HTTP 路由。
///
/// 单独放一个文件，是因为 http_api 已经 800 多行、而且那里面是「书/章/厂商」的
/// 稳定契约；TTS 还在快速长，混进去会让两边都不敢改。
library;

import 'dart:convert';
import 'dart:io';

import 'tts.dart';
import 'tts_backend.dart';
import 'tts_ffmpeg.dart';

/// 返回值：null = 这不是 TTS 路由，交给后面的分发。
///
/// 业务校验一律抛 [ArgumentError]：http_api 的统一出口会把它翻成 400，
/// 与其它路由的状态码语义保持一致（不在这里另造一套错误类型）。
Future<Object?> tryTtsApi(HttpRequest req, List<String> seg, TtsService tts) async {
  if (seg.isEmpty || seg[0] != 'v1') return null;

  // ---- 全局：状态 / ffmpeg 配置 ----
  if (seg.length == 3 && seg[1] == 'tts' && seg[2] == 'status' && req.method == 'GET') {
    return tts.status();
  }
  if (seg.length == 3 && seg[1] == 'tts' && seg[2] == 'ffmpeg') {
    if (req.method == 'GET') return tts.status()['ffmpeg'];
    if (req.method == 'POST') {
      final body = await readJson(req);
      saveFfmpegPath(
        ffmpeg: '${body['ffmpeg'] ?? ''}'.trim(),
        ffprobe: '${body['ffprobe'] ?? ''}'.trim(),
        ffplay: '${body['ffplay'] ?? ''}'.trim(),
      );
      return {'ok': true, 'ffmpeg': locateFfmpeg(refresh: true).toJson()};
    }
  }
  if (seg.length == 4 && seg[1] == 'tts' && seg[2] == 'voices' && req.method == 'GET') {
    return {'voices': [for (final v in tts.voices()) v.toJson()]};
  }

  // 没有项目上下文时的试听（设置页用）
  if (seg.length == 3 && seg[1] == 'tts' && seg[2] == 'preview' && req.method == 'POST') {
    final body = await readJson(req);
    return tts.previewGlobal(
      provider: '${body['provider'] ?? ''}',
      model: '${body['model'] ?? ''}',
      voice: '${body['voice'] ?? ''}',
      text: '${body['text'] ?? ''}',
      prompt: '${body['prompt'] ?? ''}',
      speed: (body['speed'] is num) ? (body['speed'] as num).toDouble() : 1.0,
    );
  }

  // ---- 全局 TTS 设置：选后端 / 选音色 / 音色设计描述 ----
  if (seg.length == 3 && seg[1] == 'tts' && seg[2] == 'settings') {
    if (req.method == 'GET') {
      return {
        'settings': TtsCatalog.loadSettings().toJson(),
        'backends': [for (final b in tts.backends()) b.toJson()],
        'clones': [for (final c in TtsCatalog.clones()) c.toJson()],
        'ffmpeg': tts.tools.toJson(),
      };
    }
    if (req.method == 'PUT' || req.method == 'POST') {
      final body = await readJson(req);
      final spec = (body['settings'] as Map?)?.cast<String, Object?>() ?? body;
      final next = TtsSettings.fromJson(spec);
      if (next.provider.isNotEmpty && tts.backends().every((b) => b.providerId != next.provider)) {
        throw ArgumentError('没有这个语音厂商：${next.provider}');
      }
      TtsCatalog.saveSettings(next);
      return {
        'ok': true,
        'settings': TtsCatalog.loadSettings().toJson(),
        'backends': [for (final b in tts.backends()) b.toJson()],
      };
    }
  }

  // ---- 克隆音色：参考音频上传 / 删除 ----
  if (seg.length >= 3 && seg[1] == 'tts' && seg[2] == 'clones') {
    if (seg.length == 3) {
      if (req.method == 'GET') {
        return {'clones': [for (final c in TtsCatalog.clones()) c.toJson()]};
      }
      if (req.method == 'POST') {
        final body = await readJson(req);
        final name = '${body['name'] ?? ''}'.trim();
        final path = '${body['path'] ?? ''}'.trim();
        if (name.isEmpty) throw ArgumentError('给这个声音起个名字');
        if (path.isEmpty) throw ArgumentError('缺少参考音频路径');
        final c = TtsCatalog.addClone(name, path);
        return {'ok': true, 'clone': c.toJson()};
      }
    }
    if (seg.length == 4 && req.method == 'DELETE') {
      final name = Uri.decodeComponent(seg[3]);
      final ok = TtsCatalog.removeClone(name);
      if (!ok) throw ArgumentError('没有这个克隆音色：$name');
      return {'ok': true};
    }
  }

  // ---- 项目域：/v1/projects/{pid}/tts/... ----
  if (seg.length < 4 || seg[1] != 'projects' || seg[3] != 'tts') return null;
  final pid = Uri.decodeComponent(seg[2]);
  final rest = seg.length > 4 ? seg[4] : '';

  if (rest == 'cast') {
    if (req.method == 'GET') {
      final cast = tts.ensureCast(pid);
      return {'cast': cast.toJson(), 'voices': [for (final v in tts.voices()) v.toJson()]};
    }
    if (req.method == 'PUT' || req.method == 'POST') {
      final body = await readJson(req);
      final spec = (body['cast'] as Map?)?.cast<String, Object?>() ?? body;
      if (spec.isEmpty) throw ArgumentError('缺少 cast');
      tts.saveCastFor(pid, spec);
      return {'ok': true};
    }
  }

  if (rest == 'voices' && req.method == 'GET') {
    final cast = tts.ensureCast(pid);
    return {
      'voices': [for (final v in tts.voices()) v.toJson()],
      'for_backend': [
        for (final v in tts.voicesFor(cast.provider, cast.model)) v.toJson(),
      ],
      'backend': {'provider': cast.provider, 'model': cast.model},
    };
  }

  if (rest == 'preview' && req.method == 'POST') {
    final body = await readJson(req);
    final text = '${body['text'] ?? ''}'.trim();
    if (text.isEmpty) throw ArgumentError('试听文本为空');
    return tts.preview(
      pid,
      text: text.length > 300 ? text.substring(0, 300) : text,
      voice: '${body['voice'] ?? ''}',
      provider: '${body['provider'] ?? ''}',
      model: '${body['model'] ?? ''}',
      speed: _dbl(body['speed'], 1.0),
    );
  }

  if (rest == 'chapters' && seg.length >= 6) {
    final cid = Uri.decodeComponent(seg[5]);
    if (!RegExp(r'^ch\d{3,}$').hasMatch(cid)) throw ArgumentError('非法的章节 id');

    if (seg.length == 6) {
      if (req.method == 'GET') return tts.chapterState(pid, cid);
      if (req.method == 'DELETE') {
        tts.deleteChapterAudio(pid, cid);
        return {'ok': true};
      }
    }
    if (seg.length == 7 && seg[6] == 'script' && req.method == 'GET') {
      return tts.script(pid, cid);
    }
    if (seg.length == 7 && seg[6] == 'run' && req.method == 'POST') {
      final body = await readJson(req);
      return tts.startChapter(pid, cid, force: body['force'] == true);
    }
    if (seg.length == 8 && seg[6] == 'segments' && seg[7].isNotEmpty) {
      if (req.method == 'POST') {
        final idx = int.tryParse(Uri.decodeComponent(seg[7]));
        if (idx == null) throw ArgumentError('段落序号必须是数字');
        final body = await readJson(req);
        return tts.runSegment(
          pid,
          cid,
          idx,
          voice: '${body['voice'] ?? ''}',
          ttsText: '${body['tts_text'] ?? ''}',
          speed: (body['speed'] is num) ? (body['speed'] as num).toDouble() : 0,
          clearVoice: body['clear_voice'] == true,
          clearText: body['clear_text'] == true,
        );
      }
    }
    if (seg.length == 7 && seg[6] == 'export' && req.method == 'POST') {
      final body = await readJson(req);
      final fmt = '${body['format'] ?? 'mp3'}';
      return tts.exportChapter(pid, cid, format: fmt == 'm4a' ? 'm4a' : 'mp3');
    }
  }

  if (rest == 'book' && seg.length >= 6 && seg[5] == 'export' && req.method == 'POST') {
    final body = await readJson(req);
    final fmt = '${body['format'] ?? 'mp3'}';
    return tts.exportBook(pid, format: fmt == 'm4a' ? 'm4a' : 'mp3');
  }

  return null;
}

/// 请求体读取。http_api 里那份是私有的，这里复制最少的逻辑：
/// 限制 1 MiB —— TTS 的请求体只有几十个字的文本，不该被拿来传文件。
Future<Map<String, Object?>> readJson(HttpRequest req) async {
  final bytes = <int>[];
  await for (final chunk in req) {
    bytes.addAll(chunk);
    if (bytes.length > 1024 * 1024) throw ArgumentError('请求体过大');
  }
  if (bytes.isEmpty) return <String, Object?>{};
  try {
    final data = jsonDecode(utf8.decode(bytes));
    if (data is Map) return data.cast<String, Object?>();
    throw ArgumentError('请求体必须是对象');
  } on FormatException {
    throw ArgumentError('请求体不是合法 JSON');
  }
}

double _dbl(Object? v, double fallback) =>
    v is num ? v.toDouble() : double.tryParse('$v') ?? fallback;

