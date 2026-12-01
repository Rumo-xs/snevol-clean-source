/// 工具栏左半：音频控制。
///
/// 这一栏刻意只放**高频**动作：播/停、进度、一键配音、音色。
/// 导出、清空、强制重配都收进「配音工作台」—— 工具栏上多一个按钮，
/// 正文就少一格呼吸的地方。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_player.dart';
import '../core/theme.dart';
import '../core/touch.dart';
import '../widgets/bar_buttons.dart';

class AudioBar extends StatelessWidget {
  const AudioBar({super.key, required this.state, required this.onOpenDesk});

  final AppState state;
  final VoidCallback onOpenDesk;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state.audio,
      builder: (context, _) {
        final a = state.audio;
        final hasChapter = state.currentChapterId != null;
        final hasAny = a.chapterAudio.isNotEmpty || a.hasAudio;
        final value = a.playing && a.playDuration > 0
            ? (a.playPosition / a.playDuration).clamp(0.0, 1.0)
            : (a.running && a.total > 0 ? a.done / a.total : 0.0);

        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            BarIconBtn(
              icon: a.playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
              tip: a.playing ? '停止播放' : '播放本章（没有整章文件时逐段试听）',
              enabled: hasChapter && (hasAny || a.running),
              onTap: () {
                if (a.playing) {
                  a.stopPlayback();
                } else {
                  a.playChapter();
                }
              },
            ),
            const SizedBox(width: 2),
            _MiniWave(
              value: value,
              running: a.running,
              failed: a.failed > 0,
              enabled: a.chapterAudio.isNotEmpty && a.chapterDuration > 0,
              onSeek: (f) => a.seekChapter(f),
            ),
            const SizedBox(width: 8),
            _Label(state: state),
            const SizedBox(width: 10),
            BarTextBtn(
              label: a.running
                  ? (a.total > 0 ? '${a.done}/${a.total}' : '合成中')
                  : (a.hasAudio || a.chapterAudio.isNotEmpty ? '重配' : '配音'),
              accent: true,
              bold: true,
              tip: a.running
                  ? '正在合成，点开工作台看详情'
                  : (a.hasAudio ? '已有配音：打开工作台补缺 / 重配 / 导出' : '把这一章转成有声'),
              enabled: hasChapter,
              onTap: () {
                if (a.running) {
                  onOpenDesk();
                } else if (a.hasAudio || a.chapterAudio.isNotEmpty) {
                  onOpenDesk();
                } else {
                  a.synthesize();
                }
              },
            ),
            BarIconBtn(
              icon: Icons.tune,
              tip: '配音工作台：角色音色 / 逐段试听 / 导出',
              enabled: hasChapter,
              onTap: onOpenDesk,
            ),
          ],
        );
      },
    );
  }
}

class _Label extends StatelessWidget {
  const _Label({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final a = state.audio;
    String text;
    String tip = '音频进度';
    Color color = T.textFaint;
    if (a.error != null) {
      // 合成/播放失败必须在这一条上就能看见：工具栏是用户点完按钮后
      // 视线停留的地方。只在工作台里报错，等于没报。
      text = '配音失败';
      tip = a.error!;
      color = T.accent;
    } else if (a.running) {
      text = '${a.progress['phase'] ?? ''}' == 'concat' ? '拼接中' : '合成中';
      color = T.accent;
    } else if (a.playing) {
      text = '${fmtClock(a.playPosition)}/${fmtClock(a.playDuration)}';
      color = T.textDim;
    } else if (a.chapterAudio.isNotEmpty) {
      text = fmtClock(a.chapterDuration);
    } else if (a.hasAudio) {
      text = '${a.done} 段';
    } else {
      text = '--:--';
    }
    return Tooltip(
      message: a.error != null
          ? tip
          : (a.stale ? '正文改过了，音频还是旧的' : '音频进度'),
      child: SizedBox(
        width: Touch.on ? 74 : 62,
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: number(10.5, color: color, weight: FontWeight.w500),
        ),
      ),
    );
  }
}

/// 一条细水波：既当播放进度，也当合成进度。
///
/// 不做成滑块 —— 工具栏只有 40 高，滑块要有 16 的拇指，会把这一条撑高。
/// 用可点击的波形代替：点哪跳哪，视觉上也更像"声音"而不是"表单"。
class _MiniWave extends StatefulWidget {
  const _MiniWave({
    required this.value,
    required this.running,
    required this.failed,
    required this.enabled,
    required this.onSeek,
  });

  final double value;
  final bool running;
  final bool failed;
  final bool enabled;
  final ValueChanged<double> onSeek;

  @override
  State<_MiniWave> createState() => _MiniWaveState();
}

class _MiniWaveState extends State<_MiniWave> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.value > 0 || widget.running;
    return MouseRegion(
      cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: widget.enabled
            ? (d) {
                final box = context.findRenderObject() as RenderBox?;
                if (box == null) return;
                widget.onSeek((d.localPosition.dx / box.size.width).clamp(0.0, 1.0));
              }
            : null,
        child: Container(
          width: Touch.on ? 96 : 88,
          height: Touch.btnH,
          alignment: Alignment.center,
          child: CustomPaint(
            size: Size(Touch.on ? 96 : 88, 16),
            painter: _WavePainter(
              value: widget.value.clamp(0.0, 1.0),
              active: active,
              failed: widget.failed,
              hover: _hover && widget.enabled,
            ),
          ),
        ),
      ),
    );
  }
}

class _WavePainter extends CustomPainter {
  _WavePainter({
    required this.value,
    required this.active,
    required this.failed,
    required this.hover,
  });

  final double value;
  final bool active;
  final bool failed;
  final bool hover;

  static const _bars = 26;

  @override
  void paint(Canvas canvas, Size size) {
    final gap = size.width / _bars;
    final base = failed ? T.accent : T.borderStrong;
    final lit = failed ? T.accent : T.accent;
    for (var i = 0; i < _bars; i++) {
      // 固定的伪随机高度：不随帧跳动，看起来像一段真实波形
      final h = 4.0 + ((i * 37) % 11) + (i % 5 == 0 ? 3 : 0);
      final on = (i + 1) / _bars <= value;
      final paint = Paint()
        ..color = on
            ? lit
            : (hover ? base.withValues(alpha: 0.55) : base.withValues(alpha: 0.35))
        ..strokeWidth = gap * 0.45
        ..strokeCap = StrokeCap.round;
      final x = i * gap + gap / 2;
      final cy = size.height / 2;
      canvas.drawLine(Offset(x, cy - h / 2), Offset(x, cy + h / 2), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _WavePainter old) =>
      old.value != value || old.failed != failed || old.hover != hover || old.active != active;
}
