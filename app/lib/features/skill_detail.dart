import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import '../widgets/md_text.dart';
import '../widgets/panel_widgets.dart';
import '../core/ink_icons.dart';

/// 技能包详情：frontmatter、开关、文件树、正文。
///
/// 「自动加载」是唯一会显著增加成本的开关，所以把字数直接写在旁边 ——
/// 一次写作多花的 token，用户有权在打开之前就知道。
class SkillDetail extends StatefulWidget {
  const SkillDetail({
    super.key,
    required this.state,
    required this.skill,
    required this.onChanged,
    required this.onDeleted,
  });

  final AppState state;
  final SkillInfo skill;
  final Future<void> Function() onChanged;
  final VoidCallback onDeleted;

  @override
  State<SkillDetail> createState() => _SkillDetailState();
}

class _SkillDetailState extends State<SkillDetail> {
  Map<String, dynamic>? _data;
  String? _file = 'SKILL.md';
  String _content = '';
  bool _loading = true;
  bool _busy = false;
  bool _auto = false;
  bool _enabled = true;
  String? _error;
  Map<String, dynamic>? _preview;

  AppState get s => widget.state;
  SkillInfo get k => widget.skill;

  @override
  void initState() {
    super.initState();
    _auto = k.autoLoad;
    _enabled = k.enabled;
    _load();
  }

  @override
  void didUpdateWidget(covariant SkillDetail old) {
    super.didUpdateWidget(old);
    if (old.skill.slug != widget.skill.slug) {
      _auto = k.autoLoad;
      _enabled = k.enabled;
      _file = 'SKILL.md';
      _preview = null;
      _load();
    }
  }

  Future<void> _load() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await s.client.readSkill(pid, k.slug);
      if (!mounted) return;
      setState(() {
        _data = data;
        // 引擎的键是 `content`（和知识库那次同一个毛病：读 body 永远是空）
        final body = data['body'] ?? data['content'];
        _content = body is String ? body : '';
        _file = 'SKILL.md';
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openFile(String path) async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() {
      _file = path;
      _loading = true;
    });
    try {
      final text = path == 'SKILL.md'
          ? ((_data?['body'] ?? _data?['content']) as String? ?? '')
          : await s.client.readSkillFile(pid, k.slug, path);
      if (mounted) setState(() => _content = text);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle({bool? enabled, bool? auto}) async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() {
      _busy = true;
      if (enabled != null) _enabled = enabled;
      if (auto != null) _auto = auto;
    });
    try {
      await s.client.setSkillFlags(pid, k.slug, enabled: enabled, autoLoad: auto);
      await widget.onChanged();
    } catch (e) {
      setState(() {
        _enabled = k.enabled;
        _auto = k.autoLoad;
        _error = '$e';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _previewInject() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() => _busy = true);
    try {
      // 拿当前打开章节的标题当指令，近似「这一章会加载什么」
      final ch = s.currentProject?.chapters
          .where((c) => c.id == s.currentChapterId)
          .toList();
      final instruction = ch != null && ch.isNotEmpty ? ch.first.display : '续写正文';
      final data = await s.client.skillsPreview(pid, instruction: instruction);
      if (mounted) setState(() => _preview = data);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reloadMeta() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() => _busy = true);
    try {
      await s.client.reloadSkill(pid, k.slug);
      await widget.onChanged();
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('移除技能包', style: ui(14, weight: FontWeight.w600)),
        content: Text('《${k.name}》会从本项目删除（磁盘上的原目录不受影响）。',
            style: ui(12, color: T.textDim, height: 1.7)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除', style: ui(12, color: T.red)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await s.client.deleteSkill(pid, k.slug);
      if (!mounted) return;
      widget.onDeleted();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    // 引擎两种形状都见过：`["SKILL.md", ...]` 和 `[{path, bytes}, ...]`。
    // 硬 cast 成 Map 会在前者上直接抛 "String is not a subtype of Map"，
    // 整个详情页变成红屏 —— 这不是"数据不好"，是我们没容错。
    final files = ((_data?['files'] as List?) ?? const [])
        .map((e) => e is Map
            ? e.cast<String, dynamic>()
            : <String, dynamic>{'path': '$e', 'bytes': 0})
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(),
        const Divider(height: 1, color: T.border),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(_error!, style: ui(10.5, color: T.red, height: 1.6)),
          ),
        if (k.warnings.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text('⚠ ${k.warnings.join('；')}',
                style: ui(10, color: T.accent, height: 1.6)),
          ),
        if (_preview != null) _previewBox(_preview!),
        Expanded(
          child: Row(
            children: [
              SizedBox(width: 236, child: _fileList(files)),
              const VerticalDivider(width: 1, color: T.border),
              Expanded(child: _viewer()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _header() {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      color: T.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(k.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(14, weight: FontWeight.w600)),
              ),
              if (k.version.isNotEmpty) ...[
                MetaChip('v${k.version}', color: T.textFaint),
                const SizedBox(width: 6),
              ],
              MetaChip('${k.files} 文件', color: T.textFaint),
              const SizedBox(width: 6),
              MetaChip('正文 ${k.chars} 字', color: T.blue),
              const SizedBox(width: 10),
              PanelButton(label: '预览注入', icon: Icons.visibility_outlined,
                  onTap: _busy ? null : _previewInject),
              const SizedBox(width: 6),
              PanelButton(label: '重读', icon: Icons.refresh, onTap: _busy ? null : _reloadMeta),
              const SizedBox(width: 6),
              PanelButton(label: '删除', icon: Icons.delete_outline, danger: true, onTap: _delete),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            k.description.isEmpty ? '（frontmatter 里没有 description）' : k.description,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: ui(10.5, color: T.textDim, height: 1.6),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _switch('启用', '停用后索引和正文都不再注入', _enabled,
                  (v) => _toggle(enabled: v)),
              const SizedBox(width: 20),
              _switch('自动加载', _auto ? '写正文时无条件整篇注入（约 ${k.chars} 字，'
                  '约 ${(k.chars / 1.6).round()} token/次）' : '按需：只在指令命中时注入正文，'
                  '其余时候只占一行索引',
                  _auto, (v) => _toggle(auto: v)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _switch(String title, String hint, bool value, ValueChanged<bool> onChanged) {
    return Expanded(
      child: Row(
        children: [
          SizedBox(
            height: 24,
            width: 34,
            child: FittedBox(
              fit: BoxFit.contain,
              child: Switch(
                value: value,
                onChanged: _busy ? null : onChanged,
                activeThumbColor: T.accent,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: ui(11.5)),
                Text(hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(9, color: T.textFaint, height: 1.4)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewBox(Map<String, dynamic> data) {
    final picked = (data['picked'] as List?) ?? const [];
    final chars = (data['addon_chars'] as num?)?.toInt() ?? 0;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      color: T.surfaceAlt,
      child: Row(
        children: [
          Expanded(
            child: Text(
              '这次会加载：${picked.isEmpty ? "无" : picked.map((e) => (e as Map)['name']).join("、")}'
              '｜共 $chars 字',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ui(10.5, color: T.textDim),
            ),
          ),
          InkWell(
            onTap: () => setState(() => _preview = null),
            child: const Padding(
              padding: EdgeInsets.all(3),
              child: BrushIcon(Icons.close, size: 13, color: T.textFaint),
            ),
          ),
        ],
      ),
    );
  }

  Widget _fileList(List<Map<String, dynamic>> files) {
    return Container(
      color: T.surface,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(8, 10, 8, 14),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
            child: Text('文件', style: ui(10, color: T.textFaint)),
          ),
          _fileTile('SKILL.md', 0, true),
          for (final f in files)
            if (f['path'] != 'SKILL.md')
              _fileTile('${f['path']}', (f['bytes'] as num?)?.toInt() ?? 0,
                  (f['text'] as bool?) ?? _looksText('${f['path']}')),
        ],
      ),
    );
  }

  /// 引擎的 files 里没有 `text` 字段，于是每个资产都被当成二进制、`onTap` 直接为 null
  /// —— 表现就是列表全是灰的、点了没反应。按扩展名兜底判定。
  bool _looksText(String path) {
    final dot = path.lastIndexOf('.');
    if (dot < 0) return false;
    final ext = path.substring(dot + 1).toLowerCase();
    return const {
      'md', 'markdown', 'txt', 'json', 'yaml', 'yml', 'csv', 'tsv',
      'py', 'js', 'ts', 'html', 'htm', 'css', 'xml', 'ini', 'toml', 'log'
    }.contains(ext);
  }

  Widget _fileTile(String path, int bytes, bool text) {
    final active = _file == path;
    final name = path.split('/').last;
    return InkWell(
      onTap: text ? () => _openFile(path) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
        margin: const EdgeInsets.only(bottom: 1),
        decoration: BoxDecoration(
          color: active ? T.inkSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Row(
          children: [
            BrushIcon(
              path == 'SKILL.md' ? Icons.article : Icons.description_outlined,
              size: 13,
              color: active ? T.accent : (text ? T.textFaint : T.borderStrong),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(11,
                    color: active ? T.text : (text ? T.textDim : T.textFaint)),
              ),
            ),
            if (bytes > 0)
              Text(_size(bytes), style: ui(8.5, color: T.textFaint)),
          ],
        ),
      ),
    );
  }

  String _size(int bytes) {
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)}k';
    return '$bytes';
  }

  Widget _viewer() {
    return Column(
      children: [
        Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.centerLeft,
          color: T.bg,
          child: Row(
            children: [
              Expanded(
                child: Text(_file ?? '', style: ui(10, color: T.textFaint)),
              ),
              if (_loading)
                Text('读取中…', style: ui(9.5, color: T.textFaint))
              else
                Text('${_content.length} 字', style: ui(9.5, color: T.textFaint)),
            ],
          ),
        ),
        const Divider(height: 1, color: T.border),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
            // 技能包里每一份都是 markdown（SKILL.md、references/*.md）
            child: MdText(_content, style: ui(12, color: T.textDim, height: 1.9)),
          ),
        ),
      ],
    );
  }
}
