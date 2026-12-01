/// 第一段：定声音。
///
/// 人在这一步只做一件事：**听每个角色一句，不对就换**。
/// 所以这里不合成整章、不写音频文件，只按需调一次试听（一句几十字）。
/// 顺序按"旁白 → 未知 → 有台词的角色"排：旁白是全书的声音底色，先定它。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_state.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';

class AudioCastStep extends StatefulWidget {
  const AudioCastStep({super.key, required this.state, required this.onStart});

  final AppState state;
  final VoidCallback onStart;

  @override
  State<AudioCastStep> createState() => _AudioCastStepState();
}

class _AudioCastStepState extends State<AudioCastStep> {
  /// 已经听过一句的角色：没听过的行给一个提示点，提醒"这个还没试"。
  final Set<String> _heard = {};

  AppState get state => widget.state;
  AudioState get a => state.audio;

  @override
  void initState() {
    super.initState();
    a.attachProject(state.currentProject);
  }

  /// 旁白 → 未知 → 正文里出现过的角色（按首次出场顺序）。
  List<String> _rows() {
    final seen = <String>{'旁白', '未知'};
    final out = <String>['旁白', '未知'];
    final rows = a.segments.isNotEmpty ? a.segments : a.script;
    for (final s in rows) {
      final name = '${s['speaker'] ?? ''}'.trim();
      if (name.isEmpty || seen.contains(name)) continue;
      seen.add(name);
      out.add(name);
    }
    // 角色卡里有、但这章没台词的，也列出来（下一章要用）
    for (final c in state.currentProject?.characters ?? const []) {
      if (seen.contains(c.name)) continue;
      seen.add(c.name);
      out.add(c.name);
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: a,
      builder: (context, _) {
        final rows = _rows();
        final chars = (a.cast['characters'] as Map?) ?? const {};
        final noVoice = a.voices.isEmpty;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(24, 14, 24, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '先听声音，再动手',
                          style: ui(13, weight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                  if (noVoice)
                    Text('还没有可用音色，先去设置里配一家', style: ui(10.5, color: T.accent)),
                ],
              ),
            ),
            const Divider(height: 1, color: T.inkLineFaint),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(24, 10, 24, 16),
                children: [
                  for (final name in rows)
                    _row(name, chars, isChar: name != '旁白' && name != '未知'),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _row(String name, Map chars, {required bool isChar}) {
    final row = name == '旁白'
        ? (a.cast['narrator'] as Map?)
        : name == '未知'
        ? (a.cast['unknown'] as Map?)
        : (chars[name] as Map?);
    final current = '${row?['voice'] ?? ''}';
    final voices = a.voices;
    final labels = <String>{for (final v in voices) '${v['voice']}'};
    if (current.isNotEmpty && !labels.contains(current)) labels.add(current);
    final heard = _heard.contains(name);
    final role = isChar ? _roleOf(name) : '';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          SizedBox(
            width: 132,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(12, weight: FontWeight.w600),
                ),
                if (role.isNotEmpty)
                  Text(
                    role,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(9, color: T.textFaint),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // 下拉吃满剩余宽度：原来写死 240，窗口一窄整行就往后溢出
          Expanded(
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 9),
              decoration: BoxDecoration(
                border: Border.all(color: T.inkLine),
                borderRadius: BorderRadius.circular(5),
                color: T.surfaceAlt,
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: labels.contains(current) ? current : null,
                  isExpanded: true,
                  isDense: true,
                  hint: Text('选一个声音', style: ui(10.5, color: T.textFaint)),
                  icon: const Icon(
                    Icons.expand_more,
                    size: 14,
                    color: T.textDim,
                  ),
                  dropdownColor: T.surfaceAlt,
                  style: ui(11, color: T.text),
                  items: [
                    for (final v in labels)
                      DropdownMenuItem(
                        value: v,
                        child: Text(
                          '$v · ${_labelOf(voices, v)}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) _setVoice(name, v);
                  },
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          PanelButton(
            label: heard ? '再听一句' : '听一句',
            icon: heard ? Icons.replay : Icons.volume_up_rounded,
            plainIcon: true,
            emphasis: heard ? PanelEmphasis.ghost : PanelEmphasis.outline,
            onTap: () async {
              final err = await a.auditionRole(name);
              if (!mounted) return;
              if (err == null) {
                setState(() => _heard.add(name));
              } else {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text(err, style: ui(11))));
              }
            },
          ),
          const SizedBox(width: 6),
          // 状态文字也给固定宽 + 省略号：窄窗口下它是最后一个被挤掉的
          SizedBox(
            width: 48,
            child: Text(
              heard ? '已试听' : '还没试过',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ui(9, color: heard ? T.green : T.textFaint),
            ),
          ),
        ],
      ),
    );
  }

  String _labelOf(List<Map<String, dynamic>> voices, String voice) {
    for (final v in voices) {
      if ('${v['voice']}' == voice) return '${v['label'] ?? ''}';
    }
    return '';
  }

  String _roleOf(String name) {
    for (final c in state.currentProject?.characters ?? const []) {
      if (c.name == name) {
        return c.role.isEmpty ? c.identity : c.role;
      }
    }
    return '';
  }

  void _setVoice(String name, String voice) {
    final next = Map<String, dynamic>.from(a.cast);
    if (name == '旁白') {
      next['narrator'] = {...(next['narrator'] as Map? ?? {}), 'voice': voice};
    } else if (name == '未知') {
      next['unknown'] = {...(next['unknown'] as Map? ?? {}), 'voice': voice};
    } else {
      final chars = Map<String, dynamic>.from(
        (next['characters'] as Map?) ?? const {},
      );
      chars[name] = {...(chars[name] as Map? ?? {}), 'voice': voice};
      next['characters'] = chars;
    }
    a.saveCast(next);
    // 换完立刻听一句，省一次点击
    a.auditionRole(name).then((err) {
      if (err == null && mounted) setState(() => _heard.add(name));
    });
  }
}
