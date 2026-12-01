import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/provider_draft.dart';
import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 单个模型的编辑卡片。所有改动直接写回 ModelDraft，父级统一提交。
class ModelEditCard extends StatefulWidget {
  const ModelEditCard({
    super.key,
    required this.index,
    required this.model,
    required this.caps,
    required this.onRemove,
  });

  final int index;
  final ModelDraft model;
  final List<Map<String, dynamic>> caps;
  final VoidCallback onRemove;

  @override
  State<ModelEditCard> createState() => _ModelEditCardState();
}

class _ModelEditCardState extends State<ModelEditCard> {
  late final TextEditingController _id;
  late final TextEditingController _apiId;
  late final TextEditingController _label;
  late final TextEditingController _ctxIn;
  late final TextEditingController _ctxOut;
  late final TextEditingController _priceIn;
  late final TextEditingController _priceOut;

  @override
  void initState() {
    super.initState();
    final m = widget.model;
    _id = TextEditingController(text: m.id);
    _apiId = TextEditingController(text: m.apiId);
    _label = TextEditingController(text: m.label);
    _ctxIn = TextEditingController(text: '${m.ctxIn}');
    _ctxOut = TextEditingController(text: '${m.ctxOut}');
    _priceIn = TextEditingController(text: _money(m.priceIn));
    _priceOut = TextEditingController(text: _money(m.priceOut));
  }

  String _money(double v) => v == 0 ? '' : v.toString();

  @override
  void dispose() {
    for (final c in [_id, _apiId, _label, _ctxIn, _ctxOut, _priceIn, _priceOut]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.model;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 10),
      decoration: BoxDecoration(
        color: T.surfaceAlt,
        borderRadius: BorderRadius.circular(T.radiusSm),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('模型 ${widget.index + 1}', style: ui(10.5, color: T.textFaint)),
              const Spacer(),
              InkWell(
                onTap: widget.onRemove,
                borderRadius: BorderRadius.circular(4),
                child: const Padding(
                  padding: EdgeInsets.all(3),
                  child: BrushIcon(Icons.close, size: 14, color: T.textFaint),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _pair(
            _field('模型 id', _id,
                key: ValueKey('model-id-${widget.index}'),
                onChanged: (v) => setState(() => m.id = v)),
            _field('显示名', _label, onChanged: (v) => setState(() => m.label = v)),
          ),
          const SizedBox(height: 6),
          _field('上游模型名（留空则同上）', _apiId,
              key: ValueKey('model-api-${widget.index}'),
              onChanged: (v) => setState(() => m.apiId = v)),
          const SizedBox(height: 6),
          _pair(
            _field('上下文', _ctxIn,
                numeric: true,
                onChanged: (v) => m.ctxIn = int.tryParse(v) ?? 0),
            _field('最大输出', _ctxOut,
                numeric: true,
                onChanged: (v) => m.ctxOut = int.tryParse(v) ?? 0),
          ),
          const SizedBox(height: 8),
          Text('能力', style: ui(10.5, color: T.textFaint)),
          const SizedBox(height: 4),
          Wrap(
            spacing: 5,
            runSpacing: 4,
            children: [
              for (final cap in widget.caps)
                _capChip(
                  (cap['id'] ?? '') as String,
                  (cap['label'] ?? '') as String,
                  (cap['hint'] ?? '') as String,
                ),
            ],
          ),
          const SizedBox(height: 8),
          _pair(
            _field('输入 \$/1M', _priceIn,
                numeric: true, decimal: true,
                onChanged: (v) => m.priceIn = double.tryParse(v) ?? 0),
            _field('输出 \$/1M', _priceOut,
                numeric: true, decimal: true,
                onChanged: (v) => m.priceOut = double.tryParse(v) ?? 0),
          ),
        ],
      ),
    );
  }

  Widget _pair(Widget a, Widget b) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: a),
          const SizedBox(width: 6),
          Expanded(child: b),
        ],
      );

  Widget _field(
    String hint,
    TextEditingController controller, {
    Key? key,
    bool numeric = false,
    bool decimal = false,
    ValueChanged<String>? onChanged,
  }) {
    return TextField(
      key: key,
      controller: controller,
      onChanged: onChanged,
      style: ui(11.5),
      inputFormatters: numeric
          ? [
              FilteringTextInputFormatter.allow(
                decimal ? RegExp(r'[0-9.]') : RegExp(r'[0-9]'),
              ),
            ]
          : null,
      decoration: InputDecoration(
        hintText: hint,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        hintStyle: ui(11, color: T.textFaint),
      ),
    );
  }

  Widget _capChip(String id, String label, String hint) {
    final on = widget.model.caps.contains(id);
    return Tooltip(
      message: hint,
      child: GestureDetector(
        onTap: () => setState(() {
          on ? widget.model.caps.remove(id) : widget.model.caps.add(id);
        }),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          decoration: BoxDecoration(
            color: on ? T.inkSoft : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: on ? T.accent : T.border),
          ),
          child: Text(
            label,
            style: ui(10, color: on ? T.accent : T.textFaint),
          ),
        ),
      ),
    );
  }
}
