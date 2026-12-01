/// ffmpeg / ffprobe / ffplay 的定位与调用。
///
/// 为什么不用 ffmpeg_kit：这个项目刻意零第三方依赖（见 pubspec 注释），
/// 装一个带原生代码的插件会踩「Windows 未开开发者模式」那条红线。
/// ffmpeg 本身是命令行工具，`Process.run` 就够了 —— 反而更好排错：
/// 用户能在命令行里原样重跑我们执行的那条命令。
///
/// 找不到 ffmpeg **不是致命错误**：逐段合成照样能播（每段一个 mp3），
/// 只是没有整章拼接、没有时长探测。界面要能说清缺什么、去哪配。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';

class FfmpegTools {
  const FfmpegTools({required this.ffmpeg, required this.ffprobe, required this.ffplay});

  final String ffmpeg;
  final String ffprobe;
  final String ffplay;

  bool get hasFfmpeg => ffmpeg.isNotEmpty;
  bool get hasProbe => ffprobe.isNotEmpty;
  bool get hasPlayer => ffplay.isNotEmpty;

  static const missing = FfmpegTools(ffmpeg: '', ffprobe: '', ffplay: '');

  Map<String, Object?> toJson() => {
        'ffmpeg': ffmpeg,
        'ffprobe': ffprobe,
        'ffplay': ffplay,
        'ready': hasFfmpeg,
      };
}

/// 配置文件名。用户可以在设置里指定路径，也可以直接改这个 json。
String get ffmpegConfigPath => joinPath([Paths.config, 'ffmpeg.json']);

FfmpegTools locateFfmpeg({bool refresh = false}) {
  if (!refresh) {
    final cached = _cache;
    if (cached != null) return cached;
  }
  final found = _locate();
  _cache = found;
  return found;
}

FfmpegTools? _cache;

void forgetFfmpeg() => _cache = null;

void saveFfmpegPath({String ffmpeg = '', String ffprobe = '', String ffplay = ''}) {
  Directory(Paths.config).createSync(recursive: true);
  final f = File(ffmpegConfigPath);
  final tmp = File('${f.path}.tmp');
  tmp.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({
        'ffmpeg': ffmpeg,
        'ffprobe': ffprobe,
        'ffplay': ffplay,
      }),
      flush: true);
  tmp.renameSync(f.path);
  forgetFfmpeg();
}

FfmpegTools _locate() {
  // 1) 显式配置优先：环境变量 → 配置文件
  final envPath = Platform.environment['SNEVOL_FFMPEG'];
  final cfg = _readConfig();
  for (final hint in [envPath, cfg['ffmpeg']]) {
    final hit = _resolveFrom(hint, 'ffmpeg');
    if (hit != null) {
      return FfmpegTools(
        ffmpeg: hit,
        ffprobe: _sibling(hit, 'ffprobe') ?? _probeFrom(cfg['ffprobe']) ?? '',
        ffplay: _sibling(hit, 'ffplay') ?? _probeFrom(cfg['ffplay']) ?? '',
      );
    }
  }

  // 2) PATH
  final onPath = _which('ffmpeg');
  if (onPath != null) {
    return FfmpegTools(
      ffmpeg: onPath,
      ffprobe: _which('ffprobe') ?? _sibling(onPath, 'ffprobe') ?? '',
      ffplay: _which('ffplay') ?? _sibling(onPath, 'ffplay') ?? '',
    );
  }

  // 3) 应用私有目录 / 仓库 tool / exe 同级
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  final roots = <String>[
    joinPath([Paths.home, 'tools', 'ffmpeg', 'bin']),
    joinPath([Paths.projects, '..', 'tool', 'ffmpeg', 'bin']),
    joinPath([exeDir, 'tools', 'ffmpeg', 'bin']),
    joinPath([exeDir, 'ffmpeg', 'bin']),
  ];
  for (final dir in roots) {
    final hit = _exeIn(dir, 'ffmpeg');
    if (hit != null) {
      return FfmpegTools(
        ffmpeg: hit,
        ffprobe: _exeIn(dir, 'ffprobe') ?? '',
        ffplay: _exeIn(dir, 'ffplay') ?? '',
      );
    }
  }
  return FfmpegTools.missing;
}

Map<String, String> _readConfig() {
  try {
    final f = File(ffmpegConfigPath);
    if (!f.existsSync()) return const {};
    final data = jsonDecode(f.readAsStringSync());
    if (data is! Map) return const {};
    return {for (final e in data.entries) '${e.key}': '${e.value ?? ''}'};
  } catch (_) {
    return const {};
  }
}

String? _probeFrom(String? raw) {
  final v = (raw ?? '').trim();
  return v.isEmpty ? null : v;
}

String? _resolveFrom(String? raw, String base) {
  final v = (raw ?? '').trim();
  if (v.isEmpty) return null;
  final lower = v.toLowerCase();
  if (lower.endsWith('.exe') || (!lower.endsWith('/') && File(v).existsSync())) {
    return v;
  }
  return _exeIn(v, base);
}

String? _exeIn(String dir, String base) {
  final sep = Platform.isWindows ? '\\' : '/';
  final name = Platform.isWindows ? '$base.exe' : base;
  final p = dir.endsWith('/') || dir.endsWith('\\') ? '$dir$name' : '$dir$sep$name';
  return File(p).existsSync() ? p : null;
}

String? _sibling(String exe, String base) {
  final dir = File(exe).parent.path;
  return _exeIn(dir, base);
}

String? _which(String base) {
  final paths = (Platform.environment['PATH'] ?? '').split(Platform.isWindows ? ';' : ':');
  for (final dir in paths) {
    if (dir.trim().isEmpty) continue;
    final hit = _exeIn(dir.trim(), base);
    if (hit != null) return hit;
  }
  return null;
}

/// 一条 ffmpeg 命令的结果。失败时把 stderr 末尾带回来 ——
/// 「ffmpeg 报错了」对用户没有信息量，具体哪一行才有。
class FfResult {
  const FfResult({required this.ok, required this.out, required this.err, this.code = 0});
  final bool ok;
  final String out;
  final String err;
  final int code;

  String get brief {
    final t = err.trim();
    if (t.isEmpty) return out.trim();
    return t.length > 400 ? t.substring(t.length - 400) : t;
  }
}

Future<FfResult> runFf(List<String> args, {Duration timeout = const Duration(minutes: 5)}) async {
  final tools = locateFfmpeg();
  if (!tools.hasFfmpeg) {
    return const FfResult(ok: false, out: '', err: '找不到 ffmpeg', code: -1);
  }
  try {
    final r = await Process.run(tools.ffmpeg, args, stdoutEncoding: utf8, stderrEncoding: utf8)
        .timeout(timeout);
    return FfResult(
      ok: r.exitCode == 0,
      out: '${r.stdout}',
      err: '${r.stderr}',
      code: r.exitCode,
    );
  } catch (e) {
    return FfResult(ok: false, out: '', err: '$e', code: -1);
  }
}

/// 时长（秒）。没有 ffprobe 时返回 0 —— 界面显示"--:--"，不要编一个数字。
Future<double> probeDuration(String file) async {
  final tools = locateFfmpeg();
  if (!tools.hasProbe) return 0;
  try {
    final r = await Process.run(tools.ffprobe, [
      '-v', 'error',
      '-show_entries', 'format=duration',
      '-of', 'default=nw=1:nk=1',
      file,
    ], stdoutEncoding: utf8, stderrEncoding: utf8).timeout(const Duration(seconds: 20));
    if (r.exitCode != 0) return 0;
    return double.tryParse('${r.stdout}'.trim()) ?? 0;
  } catch (_) {
    return 0;
  }
}

/// 把若干段音频按顺序拼成一个文件。
///
/// [gapSeconds] > 0 时在每段之间插静音：TTS 每段都是独立起调，
/// 不加间隔听起来像抢话；0.35s 是旁白和对白都比较自然的呼吸位。
Future<FfResult> concatAudio(
  List<String> files,
  String outPath, {
  double gapSeconds = 0.35,
  bool normalize = false,
}) async {
  if (files.isEmpty) {
    return const FfResult(ok: false, out: '', err: '没有可拼接的音频');
  }
  final tmpDir = Directory(joinPath([Paths.cacheDir, 'tts']))
    ..createSync(recursive: true);
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final listFile = File(joinPath([tmpDir.path, 'concat-$stamp.txt']));

  final lines = <String>[];
  String? silence;
  if (gapSeconds > 0.05) {
    silence = joinPath([tmpDir.path, 'silence-${gapSeconds.toStringAsFixed(2)}.mp3']);
    if (!File(silence).existsSync()) {
      final r = await runFf([
        '-y', '-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=mono',
        '-t', gapSeconds.toStringAsFixed(2),
        '-q:a', '9', silence,
      ]);
      if (!r.ok) silence = null;
    }
  }
  for (var i = 0; i < files.length; i++) {
    lines.add("file '${_quotePath(files[i])}'");
    if (silence != null && i != files.length - 1) {
      lines.add("file '${_quotePath(silence)}'");
    }
  }
  listFile.writeAsStringSync(lines.join('\n'), flush: true);

  Directory(File(outPath).parent.path).createSync(recursive: true);
  final args = <String>[
    '-y',
    '-f', 'concat',
    '-safe', '0',
    '-i', listFile.path,
    '-ar', '44100',
    '-ac', '1',
    if (normalize) ...[
      '-af', 'loudnorm=I=-16:TP=-1.5:LRA=11',
      '-ar', '44100',
    ],
    if (outPath.toLowerCase().endsWith('.m4a')) ...[
      '-c:a', 'aac',
      '-b:a', '96k',
    ] else ...[
      '-c:a', 'libmp3lame',
      '-b:a', '128k',
    ],
    outPath,
  ];
  final r = await runFf(args);
  try {
    listFile.deleteSync();
  } catch (_) {}
  return r;
}

/// 转成 wav —— 只在没有 ffplay、需要退回系统播放器时用。
Future<FfResult> toWav(String src, String outPath) =>
    runFf(['-y', '-i', src, '-ar', '44100', '-ac', '1', outPath]);

/// concat 清单里的路径：正斜杠 + 转义单引号（ffmpeg 的 `'\''` 写法）。
String _quotePath(String p) =>
    p.replaceAll('\\', '/').replaceAll("'", "'\\''");
