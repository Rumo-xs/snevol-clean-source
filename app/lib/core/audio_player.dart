/// 音频播放：用 ffplay 子进程，不引第三方插件。
///
/// 为什么不引 audioplayers / just_audio：这个项目刻意零第三方依赖
/// （pubspec 里写明了原因 —— 本机 Flutter 没开开发者模式，带原生代码的包
/// 直接构建失败）。ffplay 是 ffmpeg 套件自带的，跟合成用的是同一套工具，
/// 用户机器上装了 ffmpeg 就能播。
///
/// 代价要说清楚：ffplay 没有「暂停」API，暂停 = 杀进程 + 记住位置再起。
/// 对内联试听（每段几秒到几十秒）这个代价可以忽略；整章播放时
/// 进度条是**估算值**，不做逐帧精确同步 —— 与其假装精确，不如标注清楚。
library;

import 'agent_debug.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

class ClipPlayer extends ChangeNotifier {
  Process? _proc;
  Timer? _tick;
  Completer<void>? _done;
  String? _ffplay;
  String? _path;
  double _pos = 0;
  double _dur = 0;
  bool _playing = false;
  String _lastError = '';

  bool get playing => _playing;

  /// 一段播完（或被 stop 打断）时完成。串播用它接下一段。
  Future<void> get done => _done?.future ?? Future.value();
  String? get path => _path;
  double get position => _pos;
  double get duration => _dur;
  String get lastError => _lastError;
  bool get hasPlayer => (_ffplay ?? '').isNotEmpty;

  /// ffplay 的绝对路径由引擎探测后下发（同一个 ffmpeg 安装目录）。
  void setBinary(String? p) {
    final next = (p ?? '').trim();
    if (next == _ffplay) return;
    _ffplay = next;
  }

  Future<bool> play(
    String path, {
    double startSeconds = 0,
    double knownDuration = 0,
    double volume = 1.0,
  }) async {
    await stop();
    _lastError = '';
    final bin = _ffplay;
    if (bin == null || bin.isEmpty) {
      _lastError = '找不到 ffplay（ffmpeg 套件）';
      notifyListeners();
      return false;
    }
    if (!File(path).existsSync()) {
      _lastError = '音频文件不存在：$path';
      notifyListeners();
      return false;
    }
    try {
      _proc = await Process.start(bin, [
        '-nodisp',
        '-autoexit',
        '-loglevel', 'error',
        if (startSeconds > 0.05) ...['-ss', startSeconds.toStringAsFixed(2)],
        '-volume', (volume.clamp(0, 2) * 100).round().toString(),
        path,
      ]);
      _done = Completer<void>();
      _path = path;
      _pos = startSeconds;
      _dur = knownDuration <= 0 ? 0 : knownDuration;
      _playing = true;
      _proc!.exitCode.then((_) {
        if (_path != path) return; // 已经被下一次 play 取代
        _playing = false;
        _pos = _dur > 0 ? _dur : _pos;
        _tick?.cancel();
        if (!(_done?.isCompleted ?? true)) _done!.complete();
        notifyListeners();
      });
      _tick?.cancel();
      _tick = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (!_playing) return;
        _pos += 0.2;
        if (_dur > 0 && _pos >= _dur) {
          stop();
          return;
        }
        notifyListeners();
      });
      notifyListeners();
      return true;
    } catch (e) {
      _lastError = '播放失败：$e';
      _playing = false;
      notifyListeners();
      return false;
    }
  }

  Future<void> pause() async {
    if (!_playing) return;
    // 没有真暂停：记下位置，杀进程。resume 由调用方用 play(startSeconds) 重起。
    final keepPath = _path;
    final keepPos = _pos;
    final keepDur = _dur;
    await stop();
    _path = keepPath;
    _pos = keepPos;
    _dur = keepDur;
    notifyListeners();
  }

  Future<void> stop() async {
    _tick?.cancel();
    _tick = null;
    _playing = false;
    final p = _proc;
    _proc = null;
    _path = null;
    _pos = 0;
    _dur = 0;
    if (!(_done?.isCompleted ?? true)) _done!.complete();
    if (p != null) {
      try {
        p.kill();
      } catch (e) {
        agentTrace('warn', 'stop 失败：$e');
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _tick?.cancel();
    try {
      _proc?.kill();
    } catch (e) {
      agentTrace('warn', 'dispose 失败：$e');
    }
    super.dispose();
  }
}

String fmtClock(double seconds) {
  if (seconds <= 0 || seconds.isNaN) return '--:--';
  final total = seconds.round();
  final m = total ~/ 60;
  final s = total % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}
