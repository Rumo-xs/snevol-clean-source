import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/theme.dart';

/// 左栏厂商列表：一行一家，点谁右栏看谁。
///
/// **未配置的厂商默认不占主区**：内置了 9 家但多数没密钥，全列出来会让
/// "能用的是哪几家"变得难认。它们收在底部的可展开区里，要配的时候再展开。
class ProviderVendorList extends StatefulWidget {
  const ProviderVendorList({
    super.key,
    required this.providers,
    required this.currentId,
    required this.onSelect,
  });

  final List<ProviderInfo> providers;
  final String? currentId;
  final void Function(String id) onSelect;

  @override
  State<ProviderVendorList> createState() => _ProviderVendorListState();
}

class _ProviderVendorListState extends State<ProviderVendorList> {
  bool _showIdle = false;

  static bool _usable(ProviderInfo p) => p.hasKey || p.authType == 'none';

  @override
  Widget build(BuildContext context) {
    final ready = widget.providers.where(_usable).toList();
    final idle = widget.providers.where((p) => !_usable(p)).toList();

    return Container(
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(T.panelRadius),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 6),
            child: Row(
              children: [
                Text('已配置', style: ui(12, weight: FontWeight.w600, color: T.textDim)),
                const Spacer(),
                Text('${ready.length}', style: ui(10.5, color: T.textFaint)),
              ],
            ),
          ),
          Expanded(
            child: ready.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(
                        '还没有配好密钥的厂商。\n点右上「添加厂商」，或展开下面的未配置项。',
                        textAlign: TextAlign.center,
                        style: ui(10.5, color: T.textFaint, height: 1.7),
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    itemCount: ready.length,
                    itemBuilder: (_, i) => _row(ready[i]),
                  ),
          ),
          if (idle.isNotEmpty) ...[
            const Divider(height: 1, color: T.inkLineFaint),
            _idleToggle(idle.length),
            if (_showIdle)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 190),
                child: ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
                  itemCount: idle.length,
                  itemBuilder: (_, i) => _row(idle[i]),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _idleToggle(int count) {
    return InkWell(
      onTap: () => setState(() => _showIdle = !_showIdle),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 12, 8),
        child: Row(
          children: [
            Icon(_showIdle ? Icons.expand_more : Icons.chevron_right,
                size: 14, color: T.textFaint),
            const SizedBox(width: 4),
            Text('未配置 $count 家', style: ui(10.5, color: T.textFaint)),
          ],
        ),
      ),
    );
  }

  /// 副标题：混装厂商（文本+图片+视频…）才分类计数。
  ///
  /// 只有文本模型的厂商继续显示「N 个模型」—— 把每一行都写成「文本 2」
  /// 等于给所有厂商加一条同样的噪音，分类本来是为了区分。
  String _subtitle(ProviderInfo p, bool usable) {
    final mixed = p.models.any((m) => m.kind != 'text');
    final tail = usable ? '' : ' · 未配密钥';
    if (!mixed) return '${p.models.length} 个模型$tail';
    final n = <String, int>{};
    for (final m in p.models) {
      n[m.kind] = (n[m.kind] ?? 0) + 1;
    }
    // 只列非零项，顺序固定：文本 → 图片 → 视频 → 语音 → 向量 → 3D
    const order = ['text', 'image', 'video', 'audio', 'embedding', '3d'];
    const label = {
      'text': '文本', 'image': '图片', 'video': '视频',
      'audio': '语音', 'embedding': '向量', '3d': '3D',
    };
    final parts = [
      for (final k in order)
        if ((n[k] ?? 0) > 0) '${label[k]} ${n[k]}',
    ];
    return parts.join(' · ') + tail;
  }

  Widget _row(ProviderInfo p) {
    final on = p.id == widget.currentId;
    final usable = _usable(p);
    return GestureDetector(
      onTap: () => widget.onSelect(p.id),
      behavior: HitTestBehavior.opaque,
      child: Container(
        margin: const EdgeInsets.only(bottom: 2),
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: on ? const Color(0x142A2723) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: usable ? T.green : T.textFaint,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    p.label,
                    style: ui(12.5, color: usable ? T.text : T.textDim),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    _subtitle(p, usable),
                    style: ui(9.5, color: usable ? T.textFaint : T.red),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
