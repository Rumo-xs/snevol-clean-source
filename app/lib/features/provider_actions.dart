import '../core/agent_debug.dart';
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/provider_draft.dart';
import '../core/theme.dart';
import 'provider_dialogs.dart';
import 'remote_models_dialog.dart';

/// 厂商页里带副作用的四个动作：拉上游目录、改单个模型、复制、删除。
///
/// 抽出来的理由：这些函数都只依赖 (AppState, ProviderInfo)，跟页面怎样排版无关；
/// 留在 State 里会让那一屏一半是布局、一半是 IO，读起来跳。
/// 统一返回 bool / int，页面只负责 toast 与刷新。
Future<int> pullRemoteModels(
  BuildContext context,
  AppState state,
  ProviderInfo p,
) async {
  final existing = p.models.map((m) => m.apiId.isNotEmpty ? m.apiId : m.id).toSet();
  final picked = await showDialog<List<String>>(
    context: context,
    builder: (_) => RemoteModelsDialog(
      providerLabel: p.label,
      existing: existing,
      loader: () => state.client.remoteModels(p.id),
    ),
  );
  if (picked == null || picked.isEmpty) return 0;

  final draft = ProviderDraft.from(p);
  final have = draft.models.map((m) => m.apiId.isNotEmpty ? m.apiId : m.id).toSet();
  var added = 0;
  for (final mid in picked) {
    if (have.contains(mid)) continue;
    draft.models.add(ModelDraft.fromUpstream(mid));
    added++;
  }
  if (added == 0) return 0;
  await state.client.saveProvider(draft.toJson());
  await state.refreshProviders();
  return added;
}

/// 行内改一个模型：后端只有"整家保存"这一个接口，所以整家写回。
Future<void> saveModelPatch(
  AppState state,
  ProviderInfo p,
  String modelId, {
  required int ctxIn,
  required int ctxOut,
  required List<String> caps,
}) async {
  final draft = ProviderDraft.from(p);
  final target = draft.models.where((m) => m.id == modelId).toList();
  if (target.isEmpty) return;
  target.first
    ..ctxIn = ctxIn
    ..ctxOut = ctxOut
    ..caps = caps;
  await state.client.saveProvider(draft.toJson());
  await state.refreshProviders();
}

/// 复制成一家新的（新 ID 由对话框给）。返回新 ID，取消返回 null。
Future<String?> duplicateProviderAction(
  BuildContext context,
  AppState state,
  ProviderInfo p,
) async {
  final newId = await promptNewProviderId(context, '${p.id}_copy');
  if (newId == null || newId.isEmpty) return null;
  await state.client.duplicateProvider(p.id, newId);
  await state.refreshProviders();
  return newId;
}

/// 删除用户层配置。返回提示文案（成功给空串，取消给 null）。
Future<String?> deleteProviderAction(
  BuildContext context,
  AppState state,
  ProviderInfo p,
) async {
  if (!await confirmDeleteProvider(context, p.label)) return null;
  final r = await state.client.deleteProvider(p.id);
  await state.refreshProviders();
  if (r['ok'] != true) return '${r['message'] ?? '不能删除'}';
  return '';
}

/// 保存密钥。返回 true 表示写入成功（页面据此收起输入框）。
Future<bool> saveKeyAction(AppState state, String pid, String key) async {
  try {
    await state.client.saveKey(pid, key);
    await state.refreshProviders();
    return true;
  } catch (e) {
    agentTrace('warn', 'provider_actions 失败：$e');
    return false;
  }
}

/// 统一的轻提示。
void ghostToast(BuildContext context, String text, {bool danger = false}) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(text, style: ui(12, color: danger ? T.red : T.text)),
      backgroundColor: T.surfaceAlt,
      duration: const Duration(seconds: 2),
    ),
  );
}
