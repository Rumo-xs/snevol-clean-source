import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/theme.dart';

/// 厂商页顶部三个入口：搜索、从上游获取、添加厂商。
///
/// 三件事都作用在"当前这一栏厂商"上，所以并排放同一行；
/// 以前「从上游获取」在页头、「添加」在页头右侧、密钥在卡片里，
/// 同一类动作被拆到三个位置，找起来要扫全屏。
class ProviderToolbar extends StatefulWidget {
  const ProviderToolbar({
    super.key,
    required this.providers,
    required this.search,
    required this.onPull,
    required this.onCreate,
  });

  final List<ProviderInfo> providers;
  final TextEditingController search;
  final void Function(ProviderInfo p) onPull;
  final VoidCallback onCreate;

  @override
  State<ProviderToolbar> createState() => _ProviderToolbarState();
}

class _ProviderToolbarState extends State<ProviderToolbar> {
  @override
  Widget build(BuildContext context) {
    final usable =
        widget.providers.where((p) => p.hasKey || p.authType == 'none').toList();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 200,
          height: 30,
          child: TextField(
            controller: widget.search,
            style: ui(11.5),
            decoration: InputDecoration(
              isDense: true,
              hintText: '搜厂商或模型',
              prefixIcon: const Icon(Icons.search, size: 15, color: T.textFaint),
              suffixIcon: widget.search.text.isEmpty
                  ? null
                  : IconButton(
                      iconSize: 14,
                      icon: const Icon(Icons.close, color: T.textFaint),
                      onPressed: widget.search.clear,
                    ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        PopupMenuButton<ProviderInfo>(
          tooltip: '从上游获取模型',
          color: T.surfaceAlt,
          offset: const Offset(0, 34),
          itemBuilder: (_) {
            if (usable.isEmpty) {
              return [
                PopupMenuItem(
                  enabled: false,
                  child: Text('还没有配好密钥的厂商', style: ui(11.5, color: T.textFaint)),
                ),
              ];
            }
            return [
              for (final p in usable)
                PopupMenuItem(
                  value: p,
                  child: Text('${p.label}  ·  ${p.models.length}', style: ui(12)),
                ),
            ];
          },
          onSelected: widget.onPull,
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: T.inkLine),
            ),
            child: Center(
              child: Text('从上游获取', style: ui(11.5, color: T.textDim)),
            ),
          ),
        ),
        const SizedBox(width: 6),
        _addButton(),
      ],
    );
  }

  Widget _addButton() {
    return GestureDetector(
      onTap: widget.onCreate,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: T.inkFill,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Center(
          child: Text('添加厂商', style: ui(11.5, color: T.onAccent, weight: FontWeight.w500)),
        ),
      ),
    );
  }
}
