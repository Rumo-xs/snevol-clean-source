/// 正文里的内联音频标记。
///
/// 位置来自 **RenderEditable**：`getLocalRectForCaret` 用的是编辑器自己的排版，
/// 和光标落在同一处。早先用 TextPainter 按同样的 style 重排一遍，"差不多"是对的，
/// 实际差一个字就会换行点不同，后面整篇的标记全部歪掉（实测有标记压在字上）。
///
/// 形态：折叠态是一颗 15px 的圆形播放键（不是纯色点 —— 纯点看不出能点），
/// 悬停/播放时展开成带时长的胶囊。整章九十个标记也只是一列小圆点，不抢正文。
///
/// 为什么不把正文拆成段落控件：撤销栈、选区、输入法、滚动都绑在单个编辑器上，
/// 拆开就全碎了。这里只做浮层，正文仍然是那一个 EditableText。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_player.dart';
import '../core/theme.dart';

class InlineAudioLayer extends StatefulWidget {
  const InlineAudioLayer({
    super.key,
    required this.state,
    required this.text,
    required this.style,
    required this.width,
  });

  final AppState state;
  final String text;

  /// 保留参数：调用方按当前缩放算好字号传进来，这里不再二次排版，
  /// 但标记的视觉尺寸需与行高呼应。
  final TextStyle style;
  final double width;

  static const double _chipW = 48;
  static const double _chipH = 18;
  static const double _dot = 15;

  @override
  State<InlineAudioLayer> createState() => _InlineAudioLayerState();
}

class _InlineAudioLayerState extends State<InlineAudioLayer> {
  bool _rescheduled = false;

  /// 首帧时 RenderEditable 还没有 size，直接取会抛
  /// "A RenderObject does not have any constraints before it has been laid out"。
  /// 这里等一帧再来（只排一次，layout 完成后自然不再触发）。
  void _retryAfterLayout() {
    if (_rescheduled) return;
    _rescheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rescheduled = false;
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final text = widget.text;
    return AnimatedBuilder(
      animation: state.audio,
      builder: (context, _) {
        final a = state.audio;
        a.chapterText = text;
        if (a.segments.isEmpty || text.isEmpty) return const SizedBox.shrink();

        final re = state.editorKey.currentState?.renderEditable;
        if (re == null || !re.hasSize) {
          _retryAfterLayout();
          return const SizedBox.shrink();
        }

        final chips = <Widget>[];
        for (var i = 0; i < a.segments.length; i++) {
          final seg = a.segments[i];
          final index = _i(seg['index'], i);
          if ('${seg['path'] ?? ''}'.isEmpty) continue;
          if (!_isParagraphEnd(a.segments, i, text)) continue;

          final end = _i(seg['end']).clamp(0, text.length);
          final caret = re.getLocalRectForCaret(
            TextPosition(offset: end, affinity: TextAffinity.upstream),
          );

          // 行尾放不下就贴到纸张右侧留白里，绝不压字
          var left = caret.left + 6;
          if (left + InlineAudioLayer._chipW > re.size.width) {
            left = re.size.width + 6;
          }

          chips.add(Positioned(
            left: left,
            top: caret.top,
            child: SizedBox(
              height: caret.height,
              child: Align(
                alignment: Alignment.centerLeft,
                child: _Chip(
                  state: state,
                  seg: seg,
                  dur: _d(seg['dur']),
                  index: index,
                  playing: a.playingIndex == index,
                ),
              ),
            ),
          ));
        }

        if (chips.isEmpty) return const SizedBox.shrink();
        return Stack(clipBehavior: Clip.none, children: chips);
      },
    );
  }

  /// 段落末尾：它和下一段之间隔着换行（或它是最后一段）。
  bool _isParagraphEnd(List<Map<String, dynamic>> segs, int i, String text) {
    if (i >= segs.length - 1) return true;
    final end = _i(segs[i]['end']).clamp(0, text.length);
    final next = _i(segs[i + 1]['start']).clamp(end, text.length);
    return text.substring(end, next).contains('\n');
  }
}

class _Chip extends StatefulWidget {
  const _Chip({
    required this.state,
    required this.seg,
    required this.dur,
    required this.index,
    required this.playing,
  });

  final AppState state;
  final Map<String, dynamic> seg;
  final double dur;
  final int index;
  final bool playing;

  @override
  State<_Chip> createState() => _ChipState();
}

class _ChipState extends State<_Chip> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final speaker = '${widget.seg['speaker'] ?? '旁白'}';
    final label = speaker == '旁白' ? '旁白' : speaker;
    final expanded = _hover || widget.playing;

    return Tooltip(
      message: '$label · ${fmtClock(widget.dur)}'
          '${widget.playing ? '（点一下停止）' : '（点一下从这一段播）'}',
      waitDuration: const Duration(milliseconds: 260),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: () {
            if (widget.playing) {
              widget.state.audio.stopPlayback();
            } else {
              widget.state.audio.playParagraph(widget.index);
            }
          },
          // 命中区永远按展开后的宽度算：15px 的圆自己当热区太难点
          child: SizedBox(
            width: InlineAudioLayer._chipW,
            height: InlineAudioLayer._chipH,
            child: Align(
              alignment: Alignment.centerLeft,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 130),
                curve: Curves.easeOut,
                width: expanded ? InlineAudioLayer._chipW : InlineAudioLayer._dot,
                height: expanded ? InlineAudioLayer._chipH : InlineAudioLayer._dot,
                decoration: BoxDecoration(
                  color: widget.playing
                      ? T.accent
                      : T.accent.withValues(alpha: expanded ? 0.10 : 0.07),
                  borderRadius: BorderRadius.circular(expanded ? 9 : 8),
                  border: Border.all(
                    color: widget.playing
                        ? T.accent
                        : T.accent.withValues(alpha: expanded ? 0.30 : 0.34),
                  ),
                ),
                child: expanded
                    ? Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            widget.playing
                                ? Icons.stop_rounded
                                : Icons.play_arrow_rounded,
                            size: 12,
                            color: widget.playing ? Colors.white : T.accent,
                          ),
                          const SizedBox(width: 1),
                          Text(
                            widget.dur > 0 ? _short(widget.dur) : '播',
                            style: number(8.5,
                                color: widget.playing ? Colors.white : T.accent,
                                weight: FontWeight.w600),
                          ),
                        ],
                      )
                    : Icon(
                        widget.playing
                            ? Icons.stop_rounded
                            : Icons.play_arrow_rounded,
                        size: 11,
                        color: T.accent.withValues(alpha: 0.9),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _short(double d) {
    if (d < 60) return '${d.round()}"';
    return '${(d / 60).floor()}\'${(d % 60).round().toString().padLeft(2, '0')}"';
  }
}

int _i(Object? v, [int fallback = 0]) =>
    v is num ? v.toInt() : int.tryParse('$v') ?? fallback;

double _d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
