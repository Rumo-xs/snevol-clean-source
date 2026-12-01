import '../core/agent_debug.dart';
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'm_ui.dart';

/// 厂商编辑（新建 / 修改）——手机版。
///
/// 与桌面同一套接口，字段也一致：id / 名称 / 协议 / base_url / 鉴权 / 模型列表 / 密钥。
/// 模型可以在这里**自定义增删改**（id、发给上游的名字、能力标签、上下文窗口）。
Future<void> openProviderEditor(
  BuildContext context,
  AppState state,
  ProviderInfo? existing,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: T.surfaceAlt,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => ProviderEditorSheet(state: state, existing: existing),
  );
}

class ProviderEditorSheet extends StatefulWidget {
  const ProviderEditorSheet({super.key, required this.state, this.existing});

  final AppState state;
  final ProviderInfo? existing;

  @override
  State<ProviderEditorSheet> createState() => _ProviderEditorSheetState();
}

class _ProviderEditorSheetState extends State<ProviderEditorSheet> {
  late final TextEditingController _id;
  late final TextEditingController _label;
  late final TextEditingController _baseUrl;
  late final TextEditingController _keyRef;
  final _key = TextEditingController();

  late String _protocol;
  late bool _enabled;
  late String _authType;
  late List<Map<String, dynamic>> _models;

  List<Map<String, dynamic>> _caps = const [];
  bool _saving = false;
  bool _discovering = false;
  String? _error;

  bool get _isNew => widget.existing == null;

  @override
  void initState() {
    super.initState();
    final p = widget.existing;
    _id = TextEditingController(text: p?.id ?? '');
    _label = TextEditingController(text: p?.label ?? '');
    _baseUrl = TextEditingController(text: p?.baseUrl ?? 'https://');
    _keyRef = TextEditingController(text: p?.keyRef ?? '');
    _protocol = p?.protocol ?? 'openai';
    _enabled = p?.enabled ?? true;
    _authType = p?.authType ?? 'bearer';
    _models = [
      for (final m in (p?.models ?? const <ModelInfo>[]))
        {
          'id': m.id,
          'api_id': m.apiId,
          'label': m.label,
          'caps': [...m.caps],
          'ctx_in': m.ctxIn,
          'ctx_out': m.ctxOut,
          'price': {'input': m.priceIn, 'output': m.priceOut},
          'quality': Map<String, int>.from(m.quality),
        },
    ];
    _loadMeta();
  }

  @override
  void dispose() {
    for (final c in [_id, _label, _baseUrl, _keyRef, _key]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadMeta() async {
    try {
      final meta = await widget.state.client.providersMeta();
      final caps = ((meta['caps'] as List?) ?? const [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList();
      if (mounted) setState(() => _caps = caps);
    } catch (e) {
      agentTrace('warn', '_loadMeta 失败：$e');
      // 拉不到就用内置兜底，不挡编辑
    }
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: 0.9,
      minChildSize: 0.5,
      maxChildSize: 1,
      expand: false,
      builder: (ctx, scroll) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(_isNew ? '新建厂商' : '编辑厂商',
                      style: mSubtitle()),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: T.border),
          Expanded(
            child: ListView(
              controller: scroll,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              children: [
                _field('id（英文，唯一）', _id,
                    enabled: _isNew, hint: 'opencode / mygateway'),
                _field('显示名称', _label, hint: 'opencode zen'),
                _picker(
                  '协议',
                  _protocol,
                  const [
                    ('openai', 'OpenAI 兼容'),
                    ('anthropic', 'Anthropic Messages'),
                    ('gemini', 'Google Gemini'),
                    ('custom', '自定义（按 OpenAI 兼容）'),
                  ],
                  (v) => setState(() => _protocol = v),
                ),
                _field('base_url', _baseUrl,
                    hint: 'https://opencode.ai/zen/go/v1'),
                _picker(
                  '鉴权方式',
                  _authType,
                  const [
                    ('bearer', 'Authorization: Bearer'),
                    ('header', '自定义请求头'),
                    ('query', 'URL 参数'),
                    ('none', '不需要密钥'),
                  ],
                  (v) => setState(() => _authType = v),
                ),
                if (_authType != 'none')
                  _field('密钥', _key,
                      obscure: true,
                      hint: widget.existing?.hasKey == true
                          ? '已配置 ${widget.existing!.keyMasked}，留空不改'
                          : '粘贴 API Key'),
                if (_authType != 'none' && _authType != 'bearer')
                  _field('密钥字段名 / 参数名', _keyRef,
                      hint: 'x-api-key'),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _enabled,
                  activeThumbColor: T.accent,
                  title: Text('启用这家厂商', style: ui(15)),
                  onChanged: (v) => setState(() => _enabled = v),
                ),
                const Divider(height: 20, color: T.border),
                Row(
                  children: [
                    Expanded(
                      child: Text('模型（${_models.length}）',
                          style: ui(15, weight: FontWeight.w600)),
                    ),
                    TextButton.icon(
                      onPressed: _discovering ? null : _discover,
                      icon: Icon(Icons.cloud_download_outlined,
                          size: 16,
                          color: _discovering ? T.textFaint : T.accent),
                      label: Text(_discovering ? '探测中…' : '探测上游',
                          style: ui(13.5,
                              color: _discovering ? T.textFaint : T.accent)),
                    ),
                    TextButton.icon(
                      onPressed: _addModel,
                      icon: const Icon(Icons.add, size: 16, color: T.accent),
                      label: Text('自定义模型',
                          style: ui(13.5, color: T.accent)),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (_models.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      '还没有模型',
                      style: mCaption(),
                    ),
                  ),
                for (var i = 0; i < _models.length; i++) _modelRow(i),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(_error!, style: ui(13, color: T.red, height: 1.5)),
                ],
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
              child: Row(
                children: [
                  if (!_isNew)
                    TextButton(
                      onPressed: _saving ? null : _delete,
                      child: Text('删除',
                          style: ui(14, color: T.red)),
                    ),
                  const Spacer(),
                  SizedBox(
                    height: 44,
                    child: FilledButton(
                      onPressed: _saving ? null : _save,
                      style: FilledButton.styleFrom(
                        backgroundColor: T.accent,
                        foregroundColor: T.onAccent,
                        padding: const EdgeInsets.symmetric(horizontal: 28),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                      child: Text(_saving ? '保存中…' : '保存',
                          style: ui(15,
                              weight: FontWeight.w600, color: T.onAccent)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _field(String label, TextEditingController c,
      {bool enabled = true, bool obscure = false, String? hint}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: c,
        enabled: enabled,
        obscureText: obscure,
        style: ui(15),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          isDense: true,
          labelStyle: ui(13, color: T.textFaint),
          hintStyle: ui(13.5, color: T.textFaint),
        ),
      ),
    );
  }

  Widget _picker(String label, String value, List<(String, String)> options,
      ValueChanged<String> onPick) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: DropdownButtonFormField<String>(
        initialValue: value,
        isDense: true,
        decoration: InputDecoration(
          labelText: label,
          isDense: true,
          labelStyle: ui(13, color: T.textFaint),
        ),
        items: [
          for (final (v, text) in options)
            DropdownMenuItem(value: v, child: Text(text, style: ui(14))),
        ],
        onChanged: (v) {
          if (v != null) onPick(v);
        },
      ),
    );
  }

  Widget _modelRow(int i) {
    final m = _models[i];
    final caps = ((m['caps'] as List?) ?? const []).join(' / ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: InkWell(
        onTap: () => _editModel(i),
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
          decoration: BoxDecoration(
            color: T.surface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: T.inkLine),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${m['id']}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(14.5, weight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text('${m['label']} · $caps · ${m['ctx_in']}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mCaption()),
                  ],
                ),
              ),
              IconButton(
                tooltip: '删除模型',
                icon: const Icon(Icons.remove_circle_outline,
                    size: 18, color: T.textFaint),
                onPressed: () => setState(() => _models.removeAt(i)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 探测上游模型：接自定义端点时，别让人一个一个敲模型 id。
  ///
  /// 有的网关不实现 `/models`（或要额外权限），那就回退到手工填 ——
  /// 这个按钮只是省事，不是必由之路。
  Future<void> _discover() async {
    final base = _baseUrl.text.trim();
    if (!base.startsWith('http')) {
      setState(() => _error = '先把 base_url 填成 http(s)://… 再探测');
      return;
    }
    setState(() {
      _discovering = true;
      _error = null;
    });
    try {
      final got = await widget.state.client.discoverModels(
        base,
        apiKey: _key.text.trim(),
        providerId: _isNew ? '' : _id.text.trim(),
      );
      if (!mounted) return;
      if (got.isEmpty) {
        setState(() => _error = '上游没返回模型清单（有的网关不支持 /models，只能手填）');
        return;
      }
      final picked = await _pickDiscovered(got);
      if (!mounted || picked.isEmpty) return;
      final have = {for (final m in _models) '${m['id']}'};
      setState(() {
        for (final id in picked) {
          if (have.contains(id)) continue;
          _models.add({
            'id': id,
            'api_id': id,
            'label': id,
            // 和手工新增的默认值一致：空 caps 的模型永远不会被路由选中
            'caps': ['chat', 'long_form', 'json'],
            'ctx_in': 131072,
            'ctx_out': 8192,
            'price': {'input': 0, 'output': 0},
            'quality': <String, int>{},
          });
        }
      });
    } catch (e) {
      if (mounted) setState(() => _error = '探测失败：$e');
    } finally {
      if (mounted) setState(() => _discovering = false);
    }
  }

  Future<List<String>> _pickDiscovered(List<Map<String, dynamic>> models) async {
    final sel = <String>{};
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          backgroundColor: T.surfaceAlt,
          title: Text('上游有 ${models.length} 个模型',
              style: ui(15, weight: FontWeight.w600)),
          content: SizedBox(
            width: 460,
            height: 380,
            child: ListView.builder(
              itemCount: models.length,
              itemBuilder: (_, i) {
                final id = '${models[i]['id']}';
                return CheckboxListTile(
                  dense: true,
                  value: sel.contains(id),
                  onChanged: (v) =>
                      setLocal(() => v == true ? sel.add(id) : sel.remove(id)),
                  title: Text(id, style: ui(12.5)),
                  controlAffinity: ListTileControlAffinity.leading,
                );
              },
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text('取消', style: ui(14, color: T.textDim))),
            TextButton(
              onPressed: () {
                if (sel.isEmpty) {
                  for (final m in models) {
                    sel.add('${m['id']}');
                  }
                }
                Navigator.pop(ctx, true);
              },
              child: Text('加入', style: ui(14, color: T.accent)),
            ),
          ],
        ),
      ),
    );
    return ok == true ? sel.toList() : const [];
  }

  Future<void> _addModel() async {
    final draft = await _modelSheet(null);
    if (!mounted) return;
    if (draft == null) return;
    setState(() => _models.add(draft));
  }

  Future<void> _editModel(int i) async {
    final draft = await _modelSheet(_models[i]);
    if (!mounted) return;
    if (draft == null) return;
    setState(() => _models[i] = draft);
  }

  /// 模型编辑：id / 发给上游的名字 / 能力 / 上下文。
  Future<Map<String, dynamic>?> _modelSheet(Map<String, dynamic>? cur) {
    final id = TextEditingController(text: '${cur?['id'] ?? ''}');
    final apiId = TextEditingController(text: '${cur?['api_id'] ?? ''}');
    final label = TextEditingController(text: '${cur?['label'] ?? ''}');
    final ctxIn = TextEditingController(text: '${cur?['ctx_in'] ?? 128000}');
    final ctxOut = TextEditingController(text: '${cur?['ctx_out'] ?? 16000}');
    final picked = <String>{
      for (final c in ((cur?['caps'] as List?) ?? const [])) '$c'
    };
    if (picked.isEmpty) picked.add('chat');
    final allCaps = _caps.isEmpty
        ? const [
            {'id': 'chat', 'label': '对话'},
            {'id': 'long_form', 'label': '长文写作'},
            {'id': 'json', 'label': '结构化输出'},
            {'id': 'tools', 'label': '工具调用'},
            {'id': 'reasoning', 'label': '思维链'},
          ]
        : _caps;

    return showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: T.surfaceAlt,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx2, setLocal) => Padding(
          padding: EdgeInsets.only(
              bottom: MediaQuery.of(ctx2).viewInsets.bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Row(
                  children: [
                    Expanded(
                        child: Text(cur == null ? '自定义模型' : '编辑模型',
                            style: mSubtitle())),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  children: [
                    _field('模型 id（发给上游的名字）', id,
                        hint: 'deepseek-v4.1-flash'),
                    _field('显示名称', label, hint: 'DeepSeek V4.1 Flash'),
                    _field('api_id（留空 = 同 id）', apiId,
                        hint: 'buddy/deepseek-v4.1-flash'),
                    _field('上下文窗口（token）', ctxIn),
                    _field('单次输出上限（token）', ctxOut),
                    Padding(
                      padding: const EdgeInsets.only(top: 4, bottom: 6),
                      child: Text('能力（少了「长文写作」就不会被派写字任务）',
                          style: mCaption()),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final c in allCaps)
                          FilterChip(
                            label: Text('${c['label'] ?? c['id']}',
                                style: ui(13, color: T.textDim)),
                            selected: picked.contains('${c['id']}'),
                            selectedColor: T.accentSoft,
                            checkmarkColor: T.accent,
                            onSelected: (on) => setLocal(() {
                              on
                                  ? picked.add('${c['id']}')
                                  : picked.remove('${c['id']}');
                            }),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: SizedBox(
                    height: 44,
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () {
                        final mid = id.text.trim();
                        if (mid.isEmpty) return;
                        Navigator.pop(ctx, <String, dynamic>{
                          'id': mid,
                          'api_id': apiId.text.trim().isEmpty
                              ? mid
                              : apiId.text.trim(),
                          'label': label.text.trim().isEmpty
                              ? mid
                              : label.text.trim(),
                          'caps': picked.toList(),
                          'ctx_in': int.tryParse(ctxIn.text.trim()) ?? 128000,
                          'ctx_out': int.tryParse(ctxOut.text.trim()) ?? 16000,
                          'price': cur?['price'] ?? {'input': 0, 'output': 0},
                          'quality': cur?['quality'] ?? <String, int>{},
                        });
                      },
                      style: FilledButton.styleFrom(
                        backgroundColor: T.accent,
                        foregroundColor: T.onAccent,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                      child: Text('确定',
                          style: ui(15,
                              weight: FontWeight.w600, color: T.onAccent)),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _save() async {
    final id = _id.text.trim();
    final baseUrl = _baseUrl.text.trim();
    if (id.isEmpty) {
      setState(() => _error = 'id 不能为空');
      return;
    }
    if (baseUrl.isEmpty || baseUrl == 'https://') {
      setState(() => _error = 'base_url 不能为空');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final spec = <String, dynamic>{
      'id': id,
      'label': _label.text.trim().isEmpty ? id : _label.text.trim(),
      'protocol': _protocol,
      'base_url': baseUrl,
      'enabled': _enabled,
      'auth': {
        'type': _authType,
        'key_ref': _keyRef.text.trim(),
      },
      'models': _models,
      // 编辑既有厂商时把 quirks / notes 带回去。写成 `{}` 和 `''` 等于
      // 「手机端点一下保存」就把声明里那些开关和备注清空（桌面端也踩过同样的坑）。
      'quirks': widget.existing?.quirks ?? const <String, Object?>{},
      'notes': widget.existing?.notes ?? '',
    };
    try {
      await widget.state.client.saveProvider(spec);
      final key = _key.text.trim();
      if (key.isNotEmpty) await widget.state.client.saveKey(id, key);
      await widget.state.refreshProviders();
      if (!mounted) return;
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '$e';
      });
    }
  }

  Future<void> _delete() async {
    final id = widget.existing?.id ?? '';
    if (id.isEmpty) return;
    setState(() => _saving = true);
    try {
      final res = await widget.state.client.deleteProvider(id);
      await widget.state.refreshProviders();
      if (!mounted) return;
      if (res['ok'] == true) {
        Navigator.pop(context);
      } else {
        setState(() {
          _saving = false;
          _error = '${res['message'] ?? '删除失败'}';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '$e';
      });
    }
  }
}
