/// 第三段：听审。
///
/// 人的行为是"放着走、听到问题停下来改"，所以顶部是一条**连续播放**的控制条，
/// 下面每一行都能点——点了就从那句往下接着放，不是只播一句。
///
/// 每段的三个动作（换音色 / 改读音 / 重配）只影响这一段，
/// 改完立刻重合成并重拼整章，接着听。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_player.dart';
import '../core/audio_state.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';
import 'audio_script_list.dart';

class AudioReviewStep extends StatelessWidget {
  const AudioReviewStep({
    super.key,
    required this.state,
    this.stale = const {},
    this.onRecheck,
  });

  final AppState state;
  final Set<int> stale;
  final VoidCallback? onRecheck;

  @override
  Widget build(BuildContext context) {
    final a = state.audio;
    return AnimatedBuilder(
      animation: a,
      builder: (context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _playerBar(a),
            const Divider(height: 1, color: T.inkLineFaint),
            Expanded(child: AudioScriptList(state: state, stale: stale)),
          ],
        );
      },
    );
  }

  Widget _playerBar(AudioState a) {
    final total = a.total;
    final cur = a.playingIndex;
    final seg = cur == null
        ? null
        : a.segments.where((s) => (s['index'] is num ? (s['index'] as num).toInt() : -1) == cur).firstOrNull;
    final speaker = '${seg?['speaker'] ?? ''}';
    final playing = a.playing;

    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      color: T.surface,
      child: Row(
        children: [
          PanelButton(
            label: playing ? '停止' : '从头听',
            icon: playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
            primary: !playing,
            plainIcon: true,
            onTap: () => playing ? a.stopPlayback() : a.playFrom(0),
          ),
          const SizedBox(width: 14),
          // 段级进度：比时间轴更贴近"我听到第几句"
          SizedBox(
            width: 180,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: total > 0 && cur != null ? (cur + 1) / total : (a.running ? a.done / (total == 0 ? 1 : total) : 0),
                minHeight: 4,
                backgroundColor: T.border,
                color: T.accent,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            cur == null ? '未播放' : '第 ${cur + 1} / $total 段',
            style: number(10.5, color: T.textDim, weight: FontWeight.w500),
          ),
          if (speaker.isNotEmpty) ...[
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: T.accent.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text(speaker == '旁白' ? '旁白' : speaker,
                  style: ui(9.5, color: T.accent)),
            ),
          ],
          const Spacer(),
          if (a.chapterDuration > 0) ...[
            Text('全章 ${fmtClock(a.chapterDuration)}',
                style: number(9.5, color: T.textFaint)),
            const SizedBox(width: 14),
          ],
          PanelIconButton(
            icon: Icons.refresh,
            tip: '重新检查正文改动',
            plain: true,
            onTap: onRecheck,
          ),
        ],
      ),
    );
  }
}
