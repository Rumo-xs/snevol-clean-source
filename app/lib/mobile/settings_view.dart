
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/brand.dart';
import 'providers_view.dart';
import '../core/theme.dart';
import '../features/jethub_page.dart';
import '../features/model_picker.dart';
import 'm_ui.dart';
import 'mobile_boot.dart';

/// 设置页：一页只做设置。
///
/// 这里不塞"最近用过的书""推荐模型"，那些属于书架与选模型面板。
class SettingsView extends StatelessWidget {
  const SettingsView({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final model = _currentModel();
    final withKey = state.providers.where((p) => p.hasKey).length;
    final models = state.providers.fold<int>(0, (a, p) => a + p.models.length);

    return MPage(
      title: '设置',
      subtitle: state.statusDetail,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: [
          _label('写作模型'),
          MCard(
            onTap: () => _pickModel(context),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(model?.label ?? '还没有可用模型',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(17, weight: FontWeight.w600)),
                    ),
                    const Icon(Icons.chevron_right, size: 18, color: T.textFaint),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  model == null
                      ? '先配一把厂商密钥，或者启动网关'
                      : '${_providerLabel(state.activeModel)} · ${_fmtTokens(model.ctxIn)} 上下文',
                  style: mCaption(),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          if (model != null)
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  minimumSize: const Size(0, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => showModelSettings(context, state, state.activeModel ?? ''),
                child: Text('这个模型的档位与推理强度 ›',
                    style: ui(14, color: T.accent)),
              ),
            ),
          const SizedBox(height: M.gapLg),
          _label('厂商与模型'),
          MCard(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => ProvidersView(
                state: state,
                onBack: () => Navigator.of(context).maybePop(),
              ),
            )),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('管理厂商、密钥与模型', style: ui(16, weight: FontWeight.w600)),
                      const SizedBox(height: 3),
                      Text(
                        '$withKey 家已配密钥 · $models 个模型'
                        '（含自定义厂商与自定义模型）',
                        style: mCaption(),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, size: 18, color: T.textFaint),
              ],
            ),
          ),
          const SizedBox(height: 6),
          // 直接进桌面那套完整页面：渠道、账号列表、浏览器登录、签到、积分
          // 全都是同一份代码。手机之前只放了张"检查网关"的小卡片 —— 那才是阉割版。
          MCard(
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                backgroundColor: T.bg,
                body: SafeArea(child: JethubPage(state: state)),
              ),
            )),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('JetHub 账号', style: ui(16, weight: FontWeight.w600)),
                      const SizedBox(height: 3),
                      Text('渠道 / 账号 / 登录 / 签到 / 积分（与桌面同一套）',
                          style: mCaption()),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, size: 18, color: T.textFaint),
              ],
            ),
          ),
          const SizedBox(height: M.gapLg),
          _label('引擎'),
          MCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _kv('状态', state.statusDetail),
                _kv('厂商', '$withKey 家已配密钥 · $models 个模型'),
                _kv('书库', MobileBoot.home),
                if (state.buildStamp.isNotEmpty) _kv('版本', state.buildStamp),
              ],
            ),
          ),
          const SizedBox(height: M.gapLg),
          _label('关于'),
          MCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
            child: Row(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [T.accent, T.accentDim],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    Brand.seal,
                    style: const TextStyle(
                      fontFamily: 'MaShanZheng',
                      fontFamilyFallback: ['KaiTi', '楷体', 'SimSun'],
                      fontSize: 26,
                      height: 1.0,
                      color: T.onAccent,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(Brand.name, style: ui(17, weight: FontWeight.w600)),
                      const SizedBox(height: 3),
                      Text('长篇写作工作台 · 正文与设定都在本机',
                          style: mCaption()),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
        child: Text(text,
            style: ui(13, color: T.textFaint, weight: FontWeight.w600)),
      );

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 52, child: Text(k, style: mCaption())),
            Expanded(child: Text(v, style: ui(14, color: T.textDim, height: 1.45))),
          ],
        ),
      );

  dynamic _currentModel() {
    final ref = state.activeModel;
    if (ref == null) return null;
    for (final p in state.providers) {
      for (final m in p.models) {
        if ('${p.id}/${m.id}' == ref) return m;
      }
    }
    return null;
  }

  String _providerLabel(String? ref) {
    if (ref == null) return '';
    for (final p in state.providers) {
      if (ref.startsWith('${p.id}/')) return p.label;
    }
    return '';
  }

  String _fmtTokens(int n) {
    if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
    if (n >= 1000) return '${(n / 1000).toStringAsFixed(0)}k';
    return '$n';
  }

  /// 选模型用底部弹窗，而不是跳新页面：用户还在设置页上，
  /// 选完立刻看到结果 —— 这正是设计笔记第 4 条说的"保留上下文用 bottom sheet"。
  Future<void> _pickModel(BuildContext context) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: T.surfaceAlt,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: SizedBox(
          height: 480,
          child: ModelMenu(
            state: state,
            selected: state.activeModel,
            maxHeight: 480,
            onPick: (ref, _) => Navigator.pop(sheetCtx, ref),
          ),
        ),
      ),
    );
    if (picked == null || picked.isEmpty) return;
    state.selectModel(picked);
  }
}
