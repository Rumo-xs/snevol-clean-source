/// 设置 · 有声 TTS。
///
/// 和「模型厂商」分开是一级信息架构的决定：这里回答的是
/// 「谁在念、用什么声音、能不能克隆」，而不是「聊天用哪个模型」。
/// 所以它有自己的模型下拉、音色下拉、参考音频管理。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_player.dart';
import '../core/theme.dart';
import '../widgets/page_header.dart';
import 'tts_clone_panel.dart';

class TtsSettingsTab extends StatefulWidget {
  const TtsSettingsTab({super.key, required this.state});

  final AppState state;

  @override
  State<TtsSettingsTab> createState() => _TtsSettingsTabState();
}

class _TtsSettingsTabState extends State<TtsSettingsTab> {
  Map<String, dynamic> _data = const {};
  bool _busy = false;
  String? _err;

  String _provider = '';
  String _model = '';
  String _voice = '';
  String _prompt = '';
  double _speed = 1.0;

  final ClipPlayer _player = ClipPlayer();
  final TextEditingController _previewCtrl =
      TextEditingController(text: '风从窗缝里钻进来，灯芯晃了一下。');
  final TextEditingController _promptCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _player.dispose();
    _previewCtrl.dispose();
    _promptCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      final d = await widget.state.client.ttsSettings();
      // Tab 切走时这个 State 已经 dispose，后面整段 setState 都会炸
      if (!mounted) return;
      final s = (d['settings'] as Map?) ?? const {};
      setState(() {
        _data = d;
        _provider = '${s['provider'] ?? ''}';
        _model = '${s['model'] ?? ''}';
        _voice = '${s['voice'] ?? ''}';
        _prompt = '${s['voice_prompt'] ?? ''}';
        _speed = (s['speed'] is num) ? (s['speed'] as num).toDouble() : 1.0;
        _err = null;
      });
      _player.setBinary('${(d['ffmpeg'] as Map?)?['ffplay'] ?? ''}');
      _promptCtrl.text = _prompt;
      _normalizeSelection();
    } catch (e) {
      setState(() => _err = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<Map<String, dynamic>> get _backends => [
        for (final b in (_data['backends'] as List? ?? const []))
          if (b is Map) b.cast<String, dynamic>(),
      ];

  Map<String, dynamic>? get _backend {
    for (final b in _backends) {
      if ('${b['provider']}' == _provider) return b;
    }
    return _backends.isEmpty ? null : _backends.first;
  }

  List<Map<String, dynamic>> get _models => [
        for (final m in ((_backend?['models'] as List?) ?? const []))
          if (m is Map) m.cast<String, dynamic>(),
      ];

  Map<String, dynamic>? get _modelSpec {
    for (final m in _models) {
      if ('${m['id']}' == _model) return m;
    }
    return _models.isEmpty ? null : _models.first;
  }

  List<Map<String, dynamic>> get _clones => [
        for (final c in (_data['clones'] as List? ?? const []))
          if (c is Map) c.cast<String, dynamic>(),
      ];

  /// 下拉的值必须始终落在选项里，否则 Dropdown 会抛。
  /// 后端/模型被删、克隆被删都会让旧值失效，这里统一收敛。
  void _normalizeSelection() {
    if (_backends.isEmpty) return;
    if (_provider.isEmpty || !_backends.any((b) => '${b['provider']}' == _provider)) {
      // 默认落在**已经配好密钥**的那家，而不是字母序第一家 ——
      // 打开设置就看见一个"待配密钥"的引擎，会让人以为功能不可用。
      final withKey = _backends.where((b) => b['has_key'] == true).toList();
      _provider = '${(withKey.isEmpty ? _backends.first : withKey.first)['provider']}';
    }
    _provider = '${_backend!['provider']}';
    final models = _models;
    if (models.isNotEmpty && !models.any((m) => '${m['id']}' == _model)) {
      _model = '${models.first['id']}';
    }
    final opts = _voiceOptions();
    if (opts.isNotEmpty && !opts.any((o) => o.$1 == _voice)) {
      _voice = opts.first.$1;
    }
  }

  List<(String, String)> _voiceOptions() {
    final m = _modelSpec;
    final out = <(String, String)>[];
    for (final v in ((m?['voices'] as List?) ?? const [])) {
      if (v is Map) out.add(('${v['id']}', '${v['label'] ?? v['id']}'));
    }
    if (m?['requires_sample'] == true) {
      for (final c in _clones) {
        out.add(('clone:${c['name']}', '克隆 · ${c['name']}'));
      }
    }
    return out;
  }

  Future<void> _save() async {
    try {
      await widget.state.client.saveTtsSettings({
        'provider': _provider,
        'model': _model,
        'voice': _voice,
        'voice_prompt': _prompt,
        'speed': _speed,
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e', style: ui(11))));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_busy && _backends.isEmpty && _err == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(PageHeader.padLeft, 6, 22, 44),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_err != null) _errorBar(),
            _engineCard(),
            const SizedBox(height: 16),
            _sheet(),
            const SizedBox(height: 16),
            TtsClonePanel(
              clones: _clones,
              enabled: _backend != null &&
                  _models.any((m) => m['requires_sample'] == true),
              onChanged: _load,
              onAdd: (name, path) async {
                await widget.state.client.addTtsClone(name, path);
              },
              onRemove: (name) async {
                await widget.state.client.deleteTtsClone(name);
              },
              onPreview: (clone) => _previewWith('clone:${clone['name']}'),
            ),
            const SizedBox(height: 16),
            _ffmpegCard(),
            const SizedBox(height: 16),
            _previewCard(),
          ],
        ),
      ),
    );
  }

  Widget _errorBar() => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: T.accent.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text('读不到语音设置：$_err', style: ui(11, color: T.accent)),
      );

  Widget _engineCard() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _section('语音引擎', hint: '合成在云端完成，拼接与播放都在本机'),
        const SizedBox(height: 8),
        if (_backends.isEmpty)
          Text('引擎里没有可用的语音厂商。检查 engine/providers/ 下的声明文件。',
              style: ui(11, color: T.accent))
        else
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [for (final b in _backends) _backendCard(b)],
          ),
      ],
    );
  }

  Widget _backendCard(Map<String, dynamic> b) {
    final on = '${b['provider']}' == _provider;
    final hasKey = b['has_key'] == true;
    final models = (b['models'] as List?) ?? const [];
    return GestureDetector(
      onTap: () {
        setState(() {
          _provider = '${b['provider']}';
          _model = models.isEmpty ? '' : '${(models.first as Map)['id']}';
          _voice = '';
          _normalizeSelection();
        });
        _save();
      },
      child: Container(
        width: 224,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: on ? T.surface : T.surface.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: on ? T.accent.withValues(alpha: 0.45) : T.inkLine),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(
                    color: hasKey ? T.green : T.textFaint,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('${b['label'] ?? b['provider']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(12, weight: on ? FontWeight.w600 : FontWeight.w400)),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${_protocolLabel('${b['protocol']}')} · ${models.length} 个模型',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ui(9.5, color: T.textFaint),
            ),
            const SizedBox(height: 2),
            Text(
              hasKey ? '密钥已配' : '待配密钥',
              style: ui(9.5, color: hasKey ? T.green : T.accent),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sheet() {
    final m = _modelSpec;
    final opts = _voiceOptions();
    final requiresPrompt = m?['requiresPrompt'] == true || m?['requires_prompt'] == true;
    final concurrency = m?['concurrency'] is num ? (m!['concurrency'] as num).toInt() : 3;

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('模型与音色', style: ui(12.5, weight: FontWeight.w600)),
              const Spacer(),
              Text('并发 $concurrency 路', style: ui(9.5, color: T.textFaint)),
            ],
          ),
          const SizedBox(height: 10),
          _row('模型', _dropdown(
            value: '${m?['id'] ?? ''}',
            items: [for (final x in _models) ('${x['id']}', '${x['label'] ?? x['id']}')],
            onChanged: (v) {
              setState(() {
                _model = v;
                _voice = '';
                _normalizeSelection();
              });
              _save();
            },
          )),
          if (m != null && '${m['hint'] ?? ''}'.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 64, bottom: 6),
              child: Text('${m['hint']}', style: ui(9.5, color: T.textFaint)),
            ),
          _row('音色', Row(
            children: [
              Expanded(
                child: _dropdown(
                  value: _voice,
                  items: opts,
                  hint: opts.isEmpty ? '这个模型没有可选音色' : '选择音色',
                  onChanged: (v) {
                    setState(() => _voice = v);
                    _save();
                  },
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                onPressed: opts.isEmpty ? null : () => _previewWith(_voice),
                child: Text('试听', style: ui(11, color: T.accent)),
              ),
            ],
          )),
          if (requiresPrompt) ...[
            const SizedBox(height: 6),
            _row('音色描述', TextField(
              controller: _promptCtrl,
              style: ui(11.5),
              onChanged: (v) => _prompt = v,
              onSubmitted: (_) => _save(),
              decoration: InputDecoration(
                isDense: true,
                hintText: '如：低沉、语速偏慢、带一点沙哑的中年男声',
                hintStyle: ui(10.5, color: T.textFaint),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(5),
                  borderSide: BorderSide(color: T.inkLine),
                ),
              ),
            )),
          ],
          if (_backend?['has_key'] != true) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Text('这家还没配密钥，合成会用不了。', style: ui(10.5, color: T.accent)),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: _askKey,
                  child: Text('填密钥', style: ui(11.5, color: T.accent)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _row(String label, Widget child) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 58,
            child: Padding(
              padding: const EdgeInsets.only(top: 7),
              child: Text(label, style: ui(10.5, color: T.textFaint)),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }

  Widget _dropdown({
    required String value,
    required List<(String, String)> items,
    required ValueChanged<String> onChanged,
    String? hint,
  }) {
    final values = items.map((e) => e.$1).toSet();
    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        border: Border.all(color: T.inkLine),
        borderRadius: BorderRadius.circular(5),
        color: T.surfaceAlt,
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: values.contains(value) ? value : null,
          isExpanded: true,
          isDense: true,
          hint: Text(hint ?? '未选择', style: ui(11, color: T.textFaint)),
          icon: const Icon(Icons.expand_more, size: 15, color: T.textDim),
          dropdownColor: T.surfaceAlt,
          style: ui(11.5),
          items: [
            for (final it in items)
              DropdownMenuItem(
                value: it.$1,
                child: Text(it.$2, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }

  Widget _ffmpegCard() {
    final ff = (_data['ffmpeg'] as Map?) ?? const {};
    final ready = ff['ready'] == true;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 11, 16, 12),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('本机音频工具', style: ui(12.5, weight: FontWeight.w600)),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: (ready ? T.green : T.accent).withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(3),
                ),
                child: Text(ready ? '已就绪' : '未找到',
                    style: ui(9, color: ready ? T.green : T.accent)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            ready
                ? '${ff['ffmpeg']}'
                : '未配置 ffmpeg',
            style: ui(9.5, color: T.textFaint, height: 1.7),
          ),
        ],
      ),
    );
  }

  Widget _previewCard() {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('试听', style: ui(12.5, weight: FontWeight.w600)),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _previewCtrl,
                  style: ui(11.5),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '输入一句要试听的话',
                    hintStyle: ui(10.5, color: T.textFaint),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(5),
                      borderSide: BorderSide(color: T.inkLine),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _voice.isEmpty ? null : () => _previewWith(_voice),
                child: Text('生成并播放', style: ui(11.5, color: T.accent)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _protocolLabel(String p) {
    switch (p) {
      case 'mimo-chat':
        return '对话式接口';
      case 'openai-speech':
        return 'OpenAI 兼容';
      default:
        return p;
    }
  }

  Widget _section(String title, {String hint = ''}) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(title, style: ui(13, weight: FontWeight.w600)),
        const SizedBox(width: 10),
        if (hint.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Text(hint, style: ui(9.5, color: T.textFaint)),
          ),
      ],
    );
  }

  Future<String?> _previewWith(String voice) async {
    if (_provider.isEmpty || _model.isEmpty || voice.isEmpty) return '先选好厂商、模型与音色';
    try {
      final r = await widget.state.client.ttsPreviewGlobal(
        provider: _provider,
        model: _model,
        voice: voice,
        text: _previewCtrl.text.trim().isEmpty ? '风从窗缝里钻进来。' : _previewCtrl.text.trim(),
        prompt: _prompt,
        speed: _speed,
      );
      if (r['ok'] != true) return '${r['message'] ?? '试听失败'}';
      final ok = await _player.play('${r['path'] ?? ''}',
          knownDuration: (r['dur'] is num) ? (r['dur'] as num).toDouble() : 0);
      return ok ? null : _player.lastError;
    } catch (e) {
      return '$e';
    }
  }

  Future<void> _askKey() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('填写 ${_backend?['label'] ?? ''} 的密钥', style: ui(13.5, weight: FontWeight.w600)),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            obscureText: true,
            style: ui(12),
            decoration: InputDecoration(
              hintText: '粘贴 API Key',
              hintStyle: ui(11, color: T.textFaint),
              isDense: true,
            ),
            onSubmitted: (_) => Navigator.pop(ctx, true),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('保存', style: ui(12, color: T.accent))),
        ],
      ),
    );
    final key = ctrl.text.trim();
    ctrl.dispose();
    if (ok != true || key.isEmpty) return;
    try {
      await widget.state.client.saveKey(_provider, key);
      await widget.state.client.reloadProviders();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已保存密钥', style: ui(11))),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('保存失败：$e', style: ui(11))));
    }
  }
}
