import '../core/agent_debug.dart';
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/provider_draft.dart';
import '../core/theme.dart';
import '../widgets/page_header.dart';
import 'provider_actions.dart';
import 'provider_editor.dart';
import 'provider_models_panel.dart';
import 'provider_toolbar.dart';
import 'provider_vendor_list.dart';

/// 设置 › 模型厂商（整合版）
///
/// 以前是「一列可展开的厂商卡 + 每个模型一行 + 改任何字段都开 478 行厂商编辑器」，
/// 一层套一层。现在只有一条主线：
///
///   左栏选厂商  →  右栏看这家的模型  →  上下文/能力在行内改（写回这一家）
///
/// 密钥、编辑厂商、从上游获取、复制、删除全部收在这一家的标题行里；
/// 页面本身只负责"选谁、刷新、提示"，IO 细节在 provider_actions.dart。
class ProvidersPage extends StatefulWidget {
  const ProvidersPage({super.key, required this.state});

  final AppState state;

  @override
  State<ProvidersPage> createState() => _ProvidersPageState();
}

class _ProvidersPageState extends State<ProvidersPage> {
  final Map<String, String> _probes = {};
  final Map<String, bool> _busy = {};
  final TextEditingController _search = TextEditingController();

  Map<String, dynamic> _meta = {};
  ProviderDraft? _draft;
  bool _isNew = false;
  String? _selected;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _loadMeta();
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _loadMeta() async {
    try {
      final meta = await s.client.providersMeta();
      if (mounted) setState(() => _meta = meta);
    } catch (e) {
      agentTrace('warn', '_loadMeta 失败：$e');
      // 拉不到元数据时编辑器退化成 openai + 内置 caps，不阻塞
    }
  }

  List<Map<String, dynamic>> get _capsMeta =>
      ((_meta['caps'] as List?) ?? const []).cast<Map<String, dynamic>>();

  /// 搜索：厂商名/ID 命中，或它下面有模型命中。命中模型时只留这些厂商。
  List<ProviderInfo> get _visibleProviders {
    final all = s.providers;
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return all;
    return all.where((p) {
      if (p.id.toLowerCase().contains(q) || p.label.toLowerCase().contains(q)) return true;
      return p.models
          .any((m) => m.id.toLowerCase().contains(q) || m.label.toLowerCase().contains(q));
    }).toList();
  }

  ProviderInfo? get _current {
    final list = s.providers;
    if (list.isEmpty) return null;
    for (final p in list) {
      if (p.id == _selected) return p;
    }
    // 没选过就落到第一家可用的 —— 未配置的厂商不该占着右边的主视图
    for (final p in list) {
      if (p.hasKey || p.authType == 'none') return p;
    }
    return list.first;
  }

  Future<void> _probe(String pid, String mid) async {
    final key = '$pid/$mid';
    setState(() {
      _busy[key] = true;
      _probes[key] = '探测中…';
    });
    try {
      final r = await s.client.probe(pid, mid);
      // 探测要打上游，几百毫秒到几秒；这期间切页很正常
      if (!mounted) return;
      setState(() {
        _probes[key] = r['ok'] == true
            ? '通 · ${r['latency_ms'] ?? '-'}ms'
            // 引擎把原因写在 `error` 里（探测失败是正常结果，回 200 + ok:false）。
            // 这里原来只读 `code`，于是永远只显示「失败 · error」，原因全丢了。
            : '失败 · ${r['error'] ?? r['code'] ?? 'error'}';
      });
    } catch (e) {
      setState(() => _probes[key] = '失败 · $e');
    } finally {
      setState(() => _busy[key] = false);
    }
  }

  void _edit(ProviderInfo p) => setState(() {
        _draft = ProviderDraft.from(p);
        _isNew = false;
      });

  void _create() => setState(() {
        _draft = ProviderDraft.blank();
        _isNew = true;
      });

  Future<bool> _saveKey(String pid, String key) async {
    final ok = await saveKeyAction(s, pid, key);
    if (!ok && mounted) ghostToast(context, '保存密钥失败，检查后端日志', danger: true);
    return ok;
  }

  Future<bool> _saveModel(String modelId, int ctxIn, int ctxOut, List<String> caps) async {
    final p = _current;
    if (p == null) return false;
    try {
      await saveModelPatch(s, p, modelId, ctxIn: ctxIn, ctxOut: ctxOut, caps: caps);
      if (mounted) ghostToast(context, '已保存 $modelId');
      return true;
    } catch (e) {
      if (mounted) ghostToast(context, '保存失败：$e', danger: true);
      return false;
    }
  }

  Future<void> _pull(ProviderInfo p) async {
    try {
      final added = await pullRemoteModels(context, s, p);
      if (added > 0 && mounted) ghostToast(context, '已加入 $added 个模型到 ${p.label}');
    } catch (e) {
      if (mounted) ghostToast(context, '加入失败：$e', danger: true);
    }
  }

  Future<void> _duplicate(ProviderInfo p) async {
    try {
      final id = await duplicateProviderAction(context, s, p);
      if (!mounted) return;
      if (id != null) setState(() => _selected = id);
    } catch (e) {
      if (mounted) ghostToast(context, '复制失败：$e', danger: true);
    }
  }

  Future<void> _delete(ProviderInfo p) async {
    try {
      final msg = await deleteProviderAction(context, s, p);
      if (!mounted || msg == null) return;
      if (msg.isEmpty) {
        setState(() => _selected = null);
      } else {
        ghostToast(context, msg);
      }
    } catch (e) {
      if (mounted) ghostToast(context, '删除失败：$e', danger: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final providers = s.providers;
    final ready = providers.where((p) => p.hasKey || p.authType == 'none').length;
    final models = providers.fold<int>(0, (a, p) => a + p.models.length);
    final current = _current;

    return Row(
      children: [
        Expanded(
          child: Column(
            children: [
              PageHeader(
                meta: '$ready/${providers.length} 可用 · $models 模型',
                trailing: [
                  ProviderToolbar(
                    providers: providers,
                    search: _search,
                    onPull: _pull,
                    onCreate: _create,
                  ),
                ],
              ),
              Expanded(
                child: providers.isEmpty
                    ? _empty()
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(22, 8, 22, 18),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              width: 246,
                              child: ProviderVendorList(
                                providers: _visibleProviders,
                                currentId: current?.id,
                                onSelect: (id) => setState(() => _selected = id),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: current == null
                                  ? const SizedBox()
                                  : ProviderModelsPanel(
                                      key: ValueKey(current.id),
                                      provider: current,
                                      query: _search.text,
                                      capsMeta: _capsMeta,
                                      probes: _probes,
                                      busy: _busy,
                                      onProbe: _probe,
                                      onEditProvider: () => _edit(current),
                                      onPull: () => _pull(current),
                                      onDuplicate: () => _duplicate(current),
                                      onDelete: () => _delete(current),
                                      onSaveKey: _saveKey,
                                      onSaveModel: _saveModel,
                                    ),
                            ),
                          ],
                        ),
                      ),
              ),
            ],
          ),
        ),
        if (_draft != null)
          ProviderEditor(
            state: s,
            draft: _draft!,
            isNew: _isNew,
            meta: _meta,
            onDone: () => setState(() => _draft = null),
            onCancel: () => setState(() => _draft = null),
          ),
      ],
    );
  }

  Widget _empty() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('还没有任何厂商', style: ui(13, color: T.textDim)),
        ],
      ),
    );
  }
}
