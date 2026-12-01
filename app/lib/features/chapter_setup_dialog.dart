import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// 章节设定：这一章谁在场、谁的视角、还哪笔账。
/// 不填也能写，但上下文装配只能按"全部角色 + 最近章节"猜，长篇必漂。
class ChapterSetupDialog extends StatefulWidget {
  const ChapterSetupDialog({
    super.key,
    required this.state,
    required this.project,
    required this.chapter,
  });

  final AppState state;
  final ProjectInfo project;
  final ChapterInfo chapter;

  @override
  State<ChapterSetupDialog> createState() => _ChapterSetupDialogState();
}

class _ChapterSetupDialogState extends State<ChapterSetupDialog> {
  late String _pov = widget.chapter.pov;
  late final Set<String> _present = {...widget.chapter.present};
  late final Set<String> _debts = {...widget.chapter.debts};
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.state.client.saveChapterPlan(
        widget.project.id,
        widget.chapter.id,
        pov: _pov,
        present: _present.toList(),
        debts: _debts.toList(),
      );
      await widget.state.reloadCurrentProject();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final chars = widget.project.characters;
    final debts = widget.project.debts;

    return AlertDialog(
      backgroundColor: T.surfaceAlt,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(T.radius),
        side: const BorderSide(color: T.border),
      ),
      title: Row(
        children: [
          // 和顶栏同一个坑：章节名可以很长，裸 Text 会把 "章节设定" 挤出去
          Flexible(
            child: Text(
              widget.chapter.display,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ui(14, weight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 8),
          Text('章节设定', style: ui(11, color: T.textFaint)),
        ],
      ),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (chars.isEmpty)
                _hint('还没有角色卡'),
              if (chars.isNotEmpty) ...[
                _label('视角'),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final c in chars)
                      _chip(c.name, _pov == c.id, () {
                        setState(() => _pov = _pov == c.id ? '' : c.id);
                      }),
                  ],
                ),
                const SizedBox(height: 16),
                _label('在场角色（决定加载谁的角色卡）'),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final c in chars)
                      _chip(c.name, _present.contains(c.id), () {
                        setState(() {
                          _present.contains(c.id)
                              ? _present.remove(c.id)
                              : _present.add(c.id);
                        });
                      }),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              _label('本章要回收的伏笔'),
              if (debts.isEmpty)
                _hint('还没有伏笔')
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final d in debts)
                      _chip(
                        d.name + (d.resolved.isEmpty ? '' : '（已收）'),
                        _debts.contains(d.id),
                        () {
                          setState(() {
                            _debts.contains(d.id)
                                ? _debts.remove(d.id)
                                : _debts.add(d.id);
                          });
                        },
                        dim: d.resolved.isNotEmpty,
                      ),
                  ],
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Text(_error!, style: ui(11, color: T.red, height: 1.6)),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: ui(13, color: T.textDim)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: T.accent),
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(
                      strokeWidth: 1.6, color: T.onAccent),
                )
              : const Text('保存', style: TextStyle(color: T.onAccent)),
        ),
      ],
    );
  }

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 7),
        child: Text(text, style: ui(11, color: T.textDim)),
      );

  Widget _hint(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(text, style: ui(11, color: T.textFaint, height: 1.7)),
      );

  Widget _chip(String label, bool on, VoidCallback onTap, {bool dim = false}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: on ? T.inkSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: on ? T.accent : T.border),
        ),
        child: Text(
          label,
          style: ui(11.5,
              color: on ? T.accent : (dim ? T.textFaint : T.textDim)),
        ),
      ),
    );
  }
}
