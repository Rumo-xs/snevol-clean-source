/// 逐段脚本：切句结果 + 段级控制。
///
/// 每一段能单独做的三件事：换音色、改"念出来的字"、重合成。
/// 这三件事都**只影响这一段** —— 改角色表会波及全书，改正文会动稿子，
/// 而用户常常只是"这一句想换个声音试试""这几个数字要读成中文"。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_state.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';

class AudioScriptList extends StatelessWidget {
  const AudioScriptList({super.key, required this.state, this.stale = const {}});

  final AppState state;

  /// 正文改过、与音频对不上的段号。
  final Set<int> stale;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state.audio,
      builder: (context, _) {
        final a = state.audio;
        final rows = a.segments.isNotEmpty ? a.segments : a.script;
        if (rows.isEmpty) {
          return Center(
            child: Text('这一章还没有正文，或者还没解析', style: ui(12, color: T.textFaint)),
          );
        }
        return ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
          itemCount: rows.length,
          itemBuilder: (context, i) =>
              _Row(state: state, seg: rows[i], fallbackIndex: i, stale: stale),
        );
      },
    );
  }
}

class _Row extends StatefulWidget {
  const _Row({
    required this.state,
    required this.seg,
    required this.fallbackIndex,
    this.stale = const {},
  });

  final AppState state;
  final Map<String, dynamic> seg;
  final int fallbackIndex;
  final Set<int> stale;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final seg = widget.seg;
    final fallbackIndex = widget.fallbackIndex;
    final stale = widget.stale;
    final a = state.audio;
    final index = _i(seg['index'], fallbackIndex);
    final speaker = '${seg['speaker'] ?? '旁白'}';
    final kind = '${seg['kind'] ?? 'narration'}';
    final status = '${seg['status'] ?? ''}';
    final path = '${seg['path'] ?? ''}';
    final dur = _d(seg['dur']);
    final playing = a.playingIndex == index;
    final voiceOverride = '${seg['voice'] ?? ''}';
    final textOverride = '${seg['tts_text'] ?? ''}';

    final isNarration = speaker == '旁白';
    final isInner = kind == 'inner';
    // 说话人各有颜色：一列下来靠颜色就能分出"谁在说"，
    // 不用逐行读角色名。旁白不占色（它最多，染色会花）。
    final speakerColor = _speakerColor(speaker);
    final textColor = isNarration
        ? const Color(0xFF23201A)
        : (isInner ? const Color(0xFF2A3A4F) : const Color(0xFF0E0C09));

    final isStale = stale.contains(index);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
      // 点一行就从这里往下连续播 —— 听审时人是"听着走"，不是一句一停
      onTap: () => playing ? a.stopPlayback() : a.playFrom(index),
      child: Container(
      margin: const EdgeInsets.symmetric(vertical: 1),
      padding: const EdgeInsets.fromLTRB(10, 9, 8, 9),
      decoration: BoxDecoration(
        color: playing
            ? T.accent.withValues(alpha: 0.07)
            : (_hover ? T.surfaceHover : Colors.transparent),
        borderRadius: BorderRadius.circular(5),
        // 只有左边一条：Border 多边不同色 + borderRadius 会触发
        // "A borderRadius can only be given on borders with uniform colors"，
        // 整行直接不绘制（列表变空白，很隐蔽）。
        border: Border(
          left: BorderSide(color: playing ? T.accent : Colors.transparent, width: 2),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 30,
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text('${index + 1}'.padLeft(2, '0'),
                  style: number(10,
                      color: T.accent.withValues(alpha: 0.55),
                      weight: FontWeight.w600)),
            ),
          ),
          // 不再给每个标签铺底色：一章九十个淡色块排成一列，
          // 反而在纸上压出一条灰带，正文被推成背景。
          // 改成纯文字标签 —— 旁白用灰、角色用彩色、未知用朱砂。
          SizedBox(
            width: 44,
            child: Padding(
              padding: const EdgeInsets.only(top: 2, right: 6),
              child: Text(
                isNarration ? (isInner ? '心' : '旁') : speaker,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: ui(9.5,
                    color: isNarration
                        ? (isInner ? const Color(0xFF3D4E63) : T.textFaint)
                        : (speaker == '未知' ? T.accent : speakerColor),
                    weight: isNarration ? FontWeight.w400 : FontWeight.w700),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  textOverride.isEmpty ? '${seg['text'] ?? ''}' : textOverride,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: serif(14.6, color: textColor, height: 1.78),
                ),
                if (isStale)
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: MetaChip('正文已改', color: T.red),
                  ),
                if (voiceOverride.isNotEmpty || textOverride.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Wrap(
                      spacing: 4,
                      children: [
                        if (voiceOverride.isNotEmpty)
                          MetaChip(
                            '本段：${voiceOverride.startsWith('clone:') ? voiceOverride.substring(6) : voiceOverride}',
                            color: T.blue,
                          ),
                        if (textOverride.isNotEmpty) const MetaChip('改了读音', color: T.accent),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          _actions(context, a, index, status, path, dur, playing, voiceOverride, textOverride),
        ],
      ),
      ),
      ),
    );
  }

  Widget _actions(
    BuildContext context,
    AudioState a,
    int index,
    String status,
    String path,
    double dur,
    bool playing,
    String voiceOverride,
    String textOverride,
  ) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (dur > 0)
          SizedBox(
            width: 26,
            child: Text('${dur.round()}"',
                textAlign: TextAlign.right,
                style: number(9.5, color: T.textDim, weight: FontWeight.w500)),
          ),
        const SizedBox(width: 6),
        if (path.isEmpty)
          PanelIconButton(
            icon: status == 'error' ? Icons.refresh : Icons.play_arrow_rounded,
            tip: status == 'error' ? '重试这一段' : '还没有音频',
            size: 26,
            iconSize: 16,
            plain: true,
            onTap: status == 'error' ? () => a.retrySegment(index) : null,
          )
        else
          PanelIconButton(
            icon: playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
            tip: playing ? '停止' : '试听这一段',
            size: 26,
            iconSize: 18,
            plain: true,
            color: T.accent,
            onTap: () => playing ? a.stopPlayback() : a.playSegment(index),
          ),
        PopupMenuButton<String>(
          tooltip: '这一段换音色',
          padding: EdgeInsets.zero,
          position: PopupMenuPosition.under,
          icon: const Icon(Icons.mic_none_rounded, size: 17, color: T.textBody),
          onSelected: (v) => v == '__default__'
              ? a.retrySegment(index, clearVoice: true)
              : a.retrySegment(index, voice: v),
          itemBuilder: (_) => [
            const PopupMenuItem(
              value: '__default__',
              height: 34,
              child: Text('用角色默认音色', style: TextStyle(color: T.textDim, fontSize: 11)),
            ),
            for (final v in a.voices)
              PopupMenuItem(
                value: '${v['voice']}',
                height: 34,
                child: Text(
                  '${v['voice']} · ${v['label'] ?? ''}',
                  style: const TextStyle(fontSize: 11),
                ),
              ),
          ],
        ),
        PanelIconButton(
          icon: Icons.edit_note,
          tip: textOverride.isEmpty ? '改这一段的读音（不动正文）' : '编辑改过的读音',
          size: 26,
          iconSize: 17,
          plain: true,
          onTap: () => _editSpeak(context, a, index, textOverride),
        ),
      ],
    );
  }

  Future<void> _editSpeak(
      BuildContext context, AudioState a, int index, String current) async {
    final seg = a.segments.where((s) => _i(s['index']) == index).firstOrNull;
    final original = '${seg?['text'] ?? ''}';
    final ctrl = TextEditingController(text: current.isEmpty ? original : current);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('这一段的读音', style: ui(13.5, weight: FontWeight.w600)),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('只影响朗读，不改正文。清空 = 回到原文。',
                  style: ui(10, color: T.textFaint)),
              const SizedBox(height: 8),
              TextField(
                controller: ctrl,
                autofocus: true,
                maxLines: 4,
                minLines: 2,
                style: serif(12.5, height: 1.7),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '例如把「2024」写成「二零二四」',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('重新合成', style: ui(12, color: T.accent)),
          ),
        ],
      ),
    );
    final text = ctrl.text.trim();
    ctrl.dispose();
    if (ok != true) return;
    if (text.isEmpty || text == original) {
      await a.retrySegment(index, clearText: true);
    } else {
      await a.retrySegment(index, ttsText: text);
    }
  }
}

/// 角色色板：低饱和的墨色，压得住纸质底，也不会比正文更抢。
const _speakerPalette = <Color>[
  Color(0xFF8C3A2E), // 赭
  Color(0xFF3B5670), // 墨蓝
  Color(0xFF45603F), // 松绿
  Color(0xFF6A4560), // 绛紫
  Color(0xFF7A5A2B), // 褐金
];

Color _speakerColor(String name) {
  if (name.isEmpty || name == '旁白' || name == '未知') return T.textFaint;
  var h = 0;
  for (final code in name.codeUnits) {
    h = (h * 31 + code) & 0x7fffffff;
  }
  return _speakerPalette[h % _speakerPalette.length];
}

int _i(Object? v, [int fallback = 0]) =>
    v is num ? v.toInt() : int.tryParse('$v') ?? fallback;

double _d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
