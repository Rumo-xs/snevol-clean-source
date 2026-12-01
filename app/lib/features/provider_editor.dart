import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/provider_draft.dart';
import '../core/theme.dart';
import 'model_edit_card.dart';
import 'remote_models_dialog.dart';
import '../core/ink_icons.dart';

class ProviderEditor extends StatefulWidget {
  const ProviderEditor({
    super.key,
    required this.state,
    required this.draft,
    required this.isNew,
    required this.meta,
    required this.onDone,
    required this.onCancel,
  });

  final AppState state;
  final ProviderDraft draft;
  final bool isNew;
  final Map<String, dynamic> meta;
  final VoidCallback onDone;
  final VoidCallback onCancel;

  @override
  State<ProviderEditor> createState() => _ProviderEditorState();
}

class _ProviderEditorState extends State<ProviderEditor> {
  late final TextEditingController _id;
  late final TextEditingController _label;
  late final TextEditingController _baseUrl;
  late final TextEditingController _key;
  late final TextEditingController _keyRef;

  String? _error;
  bool _busy = false;
  bool _showKey = false;

  ProviderDraft get d => widget.draft;

  @override
  void initState() {
    super.initState();
    _id = TextEditingController(text: d.id);
    _label = TextEditingController(text: d.label);
    _baseUrl = TextEditingController(text: d.baseUrl);
    _key = TextEditingController();
    _keyRef = TextEditingController(text: d.keyRef);
  }

  @override
  void dispose() {
    for (final c in [_id, _label, _baseUrl, _key, _keyRef]) {
      c.dispose();
    }
    super.dispose();
  }

  /// meta 拉不到时用内置后备，避免 DropdownButton 因 items 为空而崩。
  List<Map<String, dynamic>> get _protocols {
    final list = ((widget.meta['protocols'] as List?) ?? []).cast<Map<String, dynamic>>();
    if (list.isNotEmpty) return list;
    return const [
      {'id': 'openai', 'label': 'OpenAI 兼容'},
      {'id': 'anthropic', 'label': 'Anthropic Messages'},
      {'id': 'gemini', 'label': 'Google Gemini'},
      {'id': 'custom', 'label': '自定义'},
    ];
  }

  List<Map<String, dynamic>> get _caps {
    final list = ((widget.meta['caps'] as List?) ?? []).cast<Map<String, dynamic>>();
    if (list.isNotEmpty) return list;
    return const [
      {'id': 'chat', 'label': '对话', 'hint': '基础可用'},
      {'id': 'long_form', 'label': '长文', 'hint': '写正文必备'},
      {'id': 'json', 'label': '结构化', 'hint': '出计划与剧本'},
      {'id': 'planning', 'label': '规划', 'hint': '做卷纲'},
      {'id': 'reasoning', 'label': '思维链', 'hint': '推理模型'},
    ];
  }

  Future<void> _save() async {
    d
      ..id = _id.text
      ..label = _label.text
      ..baseUrl = _baseUrl.text
      ..keyRef = _keyRef.text;

    final err = d.validate();
    if (err != null) {
      setState(() => _error = err);
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.state.client.saveProvider(d.toJson());
      if (_key.text.trim().isNotEmpty) {
        await widget.state.client.saveKey(d.id.trim(), _key.text.trim());
      }
      await widget.state.refreshProviders();
      widget.onDone();
    } catch (e) {
      setState(() => _error = _short(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final r = await widget.state.client.deleteProvider(d.id);
      if (r['ok'] != true) {
        setState(() => _error = (r['message'] ?? '删除失败').toString());
        return;
      }
      await widget.state.refreshProviders();
      widget.onCancel();
    } catch (e) {
      setState(() => _error = _short(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pullModels() async {
    final base = _baseUrl.text.trim();
    if (!base.startsWith('http')) {
      setState(() => _error = '先填 Base URL 再拉取');
      return;
    }
    setState(() => _error = null);

    final label = _label.text.trim().isNotEmpty
        ? _label.text.trim()
        : (_id.text.trim().isEmpty ? '上游' : _id.text.trim());

    final picked = await showDialog<List<String>>(
      context: context,
      builder: (_) => RemoteModelsDialog(
        providerLabel: label,
        existing: d.models
            .map((m) => m.apiId.isNotEmpty ? m.apiId : m.id)
            .where((s) => s.isNotEmpty)
            .toSet(),
        loader: () => widget.state.client.remoteModelsAny(
          baseUrl: base,
          protocol: d.protocol,
          // 已保存的厂商走后端存的 key；草稿态用刚输入的 key
          providerId: widget.isNew ? '' : d.id,
          key: _key.text.trim(),
        ),
      ),
    );
    if (picked == null || picked.isEmpty || !mounted) return;

    final existing = d.models.map((m) => m.id.trim()).toSet();
    setState(() {
      d.models.removeWhere((m) => m.id.trim().isEmpty);
      for (final mid in picked) {
        if (existing.contains(mid)) continue;
        d.models.add(ModelDraft.fromUpstream(mid));
      }
    });
  }

  String _short(Object e) {
    final t = e.toString().replaceFirst('Exception: ', '');
    return t.length > 200 ? '${t.substring(0, 200)}…' : t;
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 400,
      decoration: const BoxDecoration(
        color: T.surface,
        border: Border(left: BorderSide(color: T.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(),
          const Divider(height: 1, color: T.border),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _label_('厂商标识 id', '小写字母 / 数字 / - _'),
                  _input(_id, 'deepseek',
                      enabled: widget.isNew, mono: true, key: const Key('provider-id')),
                  const SizedBox(height: 12),
                  _label_('显示名'),
                  _input(_label, 'DeepSeek'),
                  const SizedBox(height: 12),
                  _label_('协议'),
                  _protocolPicker(),
                  if (_protocolHint(d.protocol).isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(_protocolHint(d.protocol),
                        style: ui(10, color: T.textFaint, height: 1.6)),
                  ],
                  const SizedBox(height: 12),
                  _label_('Base URL'),
                  _input(_baseUrl, 'https://api.deepseek.com/v1',
                      mono: true, key: const Key('provider-url')),
                  const SizedBox(height: 12),
                  _label_('API Key', d.keyMasked.isNotEmpty ? '当前：${d.keyMasked}' : '未配置'),
                  _keyField(),
                  if (d.authType != 'none') ...[
                    const SizedBox(height: 8),
                    _label_('密钥引用名', '对应 secrets.json 里的键，留空则自动生成'),
                    _input(_keyRef, 'DEEPSEEK_API_KEY', mono: true),
                  ],
                  const SizedBox(height: 14),
                  _enabledSwitch(),
                  const Divider(height: 28, color: T.border),
                  Row(
                    children: [
                      Text('模型', style: ui(11.5, weight: FontWeight.w600, color: T.textDim)),
                      const SizedBox(width: 6),
                      Text('${d.models.length}', style: ui(11, color: T.textFaint)),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: _busy ? null : _pullModels,
                        icon: const BrushIcon(Icons.cloud_download_outlined, size: 14, color: T.accent),
                        label: Text('拉取', style: ui(11.5, color: T.accent)),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: const Size(0, 28),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () => setState(() => d.models.add(ModelDraft.blank())),
                        icon: const BrushIcon(Icons.add, size: 14, color: T.textDim),
                        label: Text('手动', style: ui(11.5, color: T.textDim)),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: const Size(0, 28),
                        ),
                      ),
                    ],
                  ),
                  for (var i = 0; i < d.models.length; i++)
                    ModelEditCard(
                      key: ObjectKey(d.models[i]),
                      index: i,
                      model: d.models[i],
                      caps: _caps,
                      onRemove: () => setState(() => d.models.removeAt(i)),
                    ),
                  if (d.models.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text('还没有模型，点右上角「添加」',
                          style: ui(11.5, color: T.textFaint)),
                    ),
                ],
              ),
            ),
          ),
          if (_error != null) _errorBar(),
          _footer(),
        ],
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
      child: Row(
        children: [
          BrushIcon(widget.isNew ? Icons.add_circle_outline : Icons.tune,
              size: 15, color: T.accent),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              widget.isNew ? '新建厂商' : '编辑 · ${d.label.isEmpty ? d.id : d.label}',
              style: ui(13, weight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          InkWell(
            onTap: widget.onCancel,
            borderRadius: BorderRadius.circular(4),
            child: const Padding(
              padding: EdgeInsets.all(5),
              child: BrushIcon(Icons.close, size: 16, color: T.textDim),
            ),
          ),
        ],
      ),
    );
  }

  Widget _label_(String text, [String? hint]) => Padding(
        padding: const EdgeInsets.only(bottom: 5),
        child: Row(
          children: [
            Text(text, style: ui(11, color: T.textDim)),
            if (hint != null) ...[
              const SizedBox(width: 6),
              Expanded(
                child: Text(hint,
                    style: ui(10, color: T.textFaint),
                    overflow: TextOverflow.ellipsis),
              ),
            ],
          ],
        ),
      );

  Widget _input(
    TextEditingController c,
    String hint, {
    bool enabled = true,
    bool mono = false,
    Key? key,
  }) {
    return TextField(
      key: key,
      controller: c,
      enabled: enabled,
      style: ui(12, color: enabled ? T.text : T.textFaint).copyWith(
        fontFamily: mono ? 'Consolas' : null,
      ),
      decoration: InputDecoration(
        hintText: hint,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 9, vertical: 9),
        hintStyle: ui(11.5, color: T.textFaint),
      ),
    );
  }

  Widget _keyField() {
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _key,
            obscureText: !_showKey,
            style: ui(12).copyWith(fontFamily: 'Consolas'),
            decoration: InputDecoration(
              hintText: d.keyMasked.isEmpty ? '粘贴 API Key' : '留空则不修改',
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 9, vertical: 9),
              hintStyle: ui(11.5, color: T.textFaint),
            ),
          ),
        ),
        const SizedBox(width: 4),
        InkWell(
          onTap: () => setState(() => _showKey = !_showKey),
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: BrushIcon(
              _showKey ? Icons.visibility_off_outlined : Icons.visibility_outlined,
              size: 15,
              color: T.textFaint,
            ),
          ),
        ),
      ],
    );
  }

  /// 协议提示。方舟的坑全在 base_url 上：带不带 `/plan` 决定能不能用，
  /// 只在下拉框里写一行 label 是记不住的。
  String _protocolHint(String protocol) {
    for (final p in _protocols) {
      if (p['id'] == protocol) return '${p['hint'] ?? ''}';
    }
    return '';
  }

  Widget _protocolPicker() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        color: T.surfaceAlt,
        borderRadius: BorderRadius.circular(T.radiusSm),
        border: Border.all(color: T.inkLine),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: _protocols.any((p) => p['id'] == d.protocol) ? d.protocol : 'openai',
          isExpanded: true,
          isDense: true,
          dropdownColor: T.surfaceAlt,
          icon: const BrushIcon(Icons.expand_more, size: 16, color: T.textFaint),
          items: [
            for (final p in _protocols)
              DropdownMenuItem(
                value: p['id'] as String,
                child: Text(p['label'] as String? ?? p['id'] as String, style: ui(12)),
              ),
          ],
          onChanged: (v) => setState(() => d.protocol = v ?? 'openai'),
        ),
      ),
    );
  }

  Widget _enabledSwitch() {
    return Row(
      children: [
        Text('启用', style: ui(11.5, color: T.textDim)),
        const Spacer(),
        Switch(
          value: d.enabled,
          onChanged: (v) => setState(() => d.enabled = v),
          activeThumbColor: T.accent,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ],
    );
  }

  Widget _errorBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
      color: const Color(0x1ACC7A6B),
      child: Text(_error!, style: ui(11, color: T.red, height: 1.6)),
    );
  }

  Widget _footer() {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: T.border)),
      ),
      child: Row(
        children: [
          if (!widget.isNew && d.isCustom)
            TextButton(
              onPressed: _busy ? null : _delete,
              child: Text('删除', style: ui(11.5, color: T.red)),
            ),
          const Spacer(),
          TextButton(
            onPressed: _busy ? null : widget.onCancel,
            child: Text('取消', style: ui(12, color: T.textDim)),
          ),
          const SizedBox(width: 6),
          SizedBox(
            height: 32,
            child: FilledButton(
              onPressed: _busy ? null : _save,
              style: FilledButton.styleFrom(
                backgroundColor: T.accent,
                foregroundColor: T.onAccent,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(T.radiusSm),
                ),
              ),
              child: _busy
                  ? const SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(
                          strokeWidth: 1.6, color: T.onAccent),
                    )
                  : Text('保存',
                      style: ui(12.5,
                          weight: FontWeight.w600, color: T.onAccent)),
            ),
          ),
        ],
      ),
    );
  }
}
