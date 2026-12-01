import 'package:flutter/material.dart';

import '../core/ink_title.dart';
import '../core/ink_ui.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// 右栏顶部：这家厂商的身份 + 密钥 + 全部动作。
///
/// 把「改密钥」做成这里的一次行内展开，而不是再开一个弹窗：
/// 换 key 是最高频的操作，弹窗会让人点三次才回到列表。
class ProviderPanelHeader extends StatefulWidget {
  const ProviderPanelHeader({
    super.key,
    required this.provider,
    required this.readOnly,
    required this.onEdit,
    required this.onPull,
    required this.onDuplicate,
    required this.onDelete,
    required this.onSaveKey,
  });

  final ProviderInfo provider;

  /// 侧载厂商（jethub）：字段由宿主同步，行内改动会被覆盖，所以不给编辑入口。
  final bool readOnly;
  final VoidCallback onEdit;
  final VoidCallback onPull;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;
  final Future<bool> Function(String pid, String key) onSaveKey;

  @override
  State<ProviderPanelHeader> createState() => _ProviderPanelHeaderState();
}

class _ProviderPanelHeaderState extends State<ProviderPanelHeader> {
  bool _keyOpen = false;
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.provider;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 8,
                height: 8,
                margin: const EdgeInsets.only(top: 7),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: p.hasKey || p.authType == 'none' ? T.green : T.textFaint,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(p.label,
                              style: InkTitle.style(19), overflow: TextOverflow.ellipsis),
                        ),
                        const SizedBox(width: 8),
                        _tag(p.protocol, T.textFaint),
                        if (p.source != 'builtin') ...[
                          const SizedBox(width: 5),
                          _tag(p.source == 'overridden' ? '已覆盖' : '自定义', T.accent),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(p.baseUrl,
                        style: ui(10.5, color: T.textFaint), overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              if (!widget.readOnly) ...[
                InkButton(label: '从上游获取', dense: true, onTap: widget.onPull),
                const SizedBox(width: 6),
                InkButton(label: '编辑', dense: true, onTap: widget.onEdit),
                const SizedBox(width: 6),
                InkButton(label: '复制', dense: true, onTap: widget.onDuplicate),
                const SizedBox(width: 6),
                InkButton(
                    label: '删除', dense: true, danger: true, onTap: widget.onDelete),
              ],
            ],
          ),
          const SizedBox(height: 8),
          _keyRow(p),
        ],
      ),
    );
  }

  Widget _keyRow(ProviderInfo p) {
    if (p.authType == 'none') {
      return Text('本地端点，不需要密钥', style: ui(10.5, color: T.textFaint));
    }
    if (_keyOpen) {
      return Row(
        children: [
          // 固定 320 在右栏收窄时会顶出按钮；改成可收缩
          Expanded(
            child: SizedBox(
            width: 320,
            child: TextField(
              controller: _ctrl,
              obscureText: true,
              autofocus: true,
              style: ui(12),
              decoration: InputDecoration(
                isDense: true,
                hintText: '粘贴 ${p.keyRef.isEmpty ? 'API Key' : p.keyRef}',
              ),
              onSubmitted: (_) => _submit(p),
            ),
          ),
          ),
          const SizedBox(width: 8),
          InkButton(
              label: '保存', kind: InkButtonKind.ink, dense: true, onTap: () => _submit(p)),
          const SizedBox(width: 6),
          InkButton(label: '取消', dense: true, onTap: () => setState(() => _keyOpen = false)),
        ],
      );
    }
    return Row(
      children: [
        Text('密钥', style: ui(10.5, color: T.textFaint)),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            p.hasKey ? (p.keyMasked.isEmpty ? '已配置' : p.keyMasked) : '未配置',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: ui(11, color: p.hasKey ? T.textDim : T.red),
          ),
        ),
        const SizedBox(width: 10),
        if (p.keyRef.isNotEmpty)
          Flexible(
            child: Text(p.keyRef,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(9.5, color: T.textFaint)),
          ),
        const Spacer(),
        InkButton(
          label: p.hasKey ? '更换密钥' : '配置密钥',
          dense: true,
          onTap: () => setState(() => _keyOpen = true),
        ),
      ],
    );
  }

  Future<void> _submit(ProviderInfo p) async {
    final ok = await widget.onSaveKey(p.id, _ctrl.text.trim());
    if (!mounted) return;
    if (ok) {
      _ctrl.clear();
      setState(() => _keyOpen = false);
    }
  }

  Widget _tag(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(text, style: ui(9.5, color: color)),
    );
  }
}
