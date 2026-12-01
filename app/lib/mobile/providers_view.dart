import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'm_ui.dart';
import 'provider_edit_sheet.dart';

/// 厂商与模型管理（手机/平板）。
///
/// 和桌面共用同一批接口：GET /v1/providers、PUT /v1/providers/{id}、
/// PUT /v1/providers/{id}/key、DELETE /v1/providers/{id}。
/// （这几条在 Dart 引擎里原本是缺的，本次补齐 —— 否则界面能填、存不进去。）
class ProvidersView extends StatelessWidget {
  const ProvidersView({super.key, required this.state, this.onBack});

  final AppState state;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    // 保存/删除后引擎会 reload，state.providers 随之变化；这个页面是 push 出来的路由，
    // 不在外壳那层 AnimatedBuilder 里，必须自己监听，否则数字一直是旧的（踩过）。
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final list = [...state.providers]
      ..sort((a, b) {
        // 有密钥的、启用中的排前面：用户 90% 时间只碰这几家
        final score = (p) => (p.hasKey ? 0 : 2) + (p.enabled ? 0 : 1);
        final d = score(a).compareTo(score(b));
        return d != 0 ? d : a.label.compareTo(b.label);
      });
    final withKey = list.where((p) => p.hasKey).length;
    final models = list.fold<int>(0, (a, p) => a + p.models.length);

    return MPage(
      title: '厂商与模型',
      subtitle: '${list.length} 家 · $withKey 家已配密钥 · $models 个模型',
      actions: [
        if (onBack != null)
          IconButton(
            tooltip: '返回',
            icon: const Icon(Icons.arrow_back, size: 22, color: T.textDim),
            onPressed: onBack,
          ),
        IconButton(
          tooltip: '新建厂商',
          icon: const Icon(Icons.add, size: 22, color: T.accent),
          onPressed: () => openProviderEditor(context, state, null),
        ),
      ],
      child: ListView.separated(
        padding: const EdgeInsets.only(bottom: 40),
        itemCount: list.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (context, i) => _card(context, list[i]),
      ),
    );
  }

  Widget _card(BuildContext context, ProviderInfo p) {
    return MCard(
      onTap: () => openProviderEditor(context, state, p),
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(p.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(16, weight: FontWeight.w600)),
              ),
              if (!p.enabled)
                _tag('停用', T.textFaint)
              else if (p.hasKey)
                _tag('已配密钥', T.green)
              else
                _tag('缺密钥', T.accent),
              const SizedBox(width: 4),
              const Icon(Icons.chevron_right, size: 18, color: T.textFaint),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${p.protocol} · ${p.models.length} 个模型'
            '${p.source == 'builtin' ? ' · 内置' : ' · 自定义/覆盖'}',
            style: mCaption(),
          ),
          if (p.baseUrl.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(p.baseUrl,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(12.5, color: T.textFaint)),
          ],
        ],
      ),
    );
  }

  Widget _tag(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(text, style: ui(11, color: color, weight: FontWeight.w600)),
      );
}
