import 'package:flutter/material.dart';

import '../core/ink_ui.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// 模型行内快捷编辑：只改「上下文窗口 + 能力标签」这两样最常改的。
///
/// 名称、远端 id、价格仍归厂商编辑器管 —— 那些是配置期一次定死的，
/// 天天改的只有"这模型能吃多长"和"它算不算长文/JSON"。
class ModelInlineEditor extends StatefulWidget {
  const ModelInlineEditor({
    super.key,
    required this.model,
    required this.capsMeta,
    required this.onSave,
    required this.onCancel,
  });

  final ModelInfo model;
  final List<Map<String, dynamic>> capsMeta;

  /// 返回 true 表示已保存，外部可以收起这一行。
  final Future<bool> Function(int ctxIn, int ctxOut, List<String> caps) onSave;
  final VoidCallback onCancel;

  @override
  State<ModelInlineEditor> createState() => _ModelInlineEditorState();
}

class _ModelInlineEditorState extends State<ModelInlineEditor> {
  late final TextEditingController _ctxIn =
      TextEditingController(text: '${widget.model.ctxIn}');
  late final TextEditingController _ctxOut =
      TextEditingController(text: '${widget.model.ctxOut}');
  late final Set<String> _caps = widget.model.caps.toSet();
  bool _saving = false;

  @override
  void dispose() {
    _ctxIn.dispose();
    _ctxOut.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final ok = await widget.onSave(
      int.tryParse(_ctxIn.text.trim()) ?? widget.model.ctxIn,
      int.tryParse(_ctxOut.text.trim()) ?? widget.model.ctxOut,
      _caps.toList()..sort(),
    );
    if (mounted) setState(() => _saving = false);
    if (ok && mounted) widget.onCancel();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 8, 14, 12),
      color: const Color(0x082A2723),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _num('上下文输入', _ctxIn),
              const SizedBox(width: 10),
              _num('单次输出', _ctxOut),
              const Spacer(),
              InkButton(
                label: _saving ? '保存中…' : '保存',
                kind: InkButtonKind.ink,
                dense: true,
                onTap: _saving ? null : _save,
              ),
              const SizedBox(width: 6),
              InkButton(label: '取消', dense: true, onTap: _saving ? null : widget.onCancel),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final c in widget.capsMeta)
                InkChip(
                  label: '${c['label'] ?? c['id']}',
                  dense: true,
                  active: _caps.contains('${c['id']}'),
                  onTap: () => setState(() {
                    final id = '${c['id']}';
                    if (!_caps.remove(id)) _caps.add(id);
                  }),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _num(String label, TextEditingController ctrl) {
    return Row(
      children: [
        Text(label, style: ui(10, color: T.textFaint)),
        const SizedBox(width: 6),
        SizedBox(
          width: 92,
          child: TextField(
            controller: ctrl,
            style: ui(11.5),
            decoration: const InputDecoration(isDense: true),
          ),
        ),
      ],
    );
  }
}
