/// 声音克隆：上传一段参考音频，之后就能把它当作一个"音色"用在角色上。
///
/// 参考音频会被复制进 `<home>/tts/clones/`，不是引用原路径 ——
/// 用户随时可能挪走桌面上的那个文件，而这本书的配音应当还能重建。
library;

import 'package:flutter/material.dart';

import '../core/native_bridge.dart';
import '../core/theme.dart';

class TtsClonePanel extends StatefulWidget {
  const TtsClonePanel({
    super.key,
    required this.clones,
    required this.enabled,
    required this.onChanged,
    required this.onAdd,
    required this.onRemove,
    required this.onPreview,
  });

  final List<Map<String, dynamic>> clones;

  /// 当前后端是否支持克隆（有 requires_sample 的模型）。
  final bool enabled;
  final VoidCallback onChanged;
  final Future<void> Function(String name, String path) onAdd;
  final Future<void> Function(String name) onRemove;
  final Future<String?> Function(Map<String, dynamic> clone) onPreview;

  @override
  State<TtsClonePanel> createState() => _TtsClonePanelState();
}

class _TtsClonePanelState extends State<TtsClonePanel> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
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
              Text('声音克隆', style: ui(12.5, weight: FontWeight.w600)),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: T.accent.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(3),
                ),
                child: Text('并发 1', style: ui(9, color: T.accent)),
              ),
              const Spacer(),
              if (widget.enabled)
                TextButton(
                  onPressed: _busy ? null : _upload,
                  child: Text('上传参考音频', style: ui(11.5, color: T.accent)),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            widget.enabled ? '5–30 秒 mp3/wav，无背景音' : '当前模型不支持克隆',
            style: ui(10, color: T.textFaint, height: 1.7),
          ),
          const SizedBox(height: 10),
          if (widget.clones.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('还没有克隆音色', style: ui(11, color: T.textFaint)),
            )
          else
            for (final c in widget.clones) _row(c),
        ],
      ),
    );
  }

  Widget _row(Map<String, dynamic> c) {
    final name = '${c['name'] ?? ''}';
    final file = '${c['file'] ?? ''}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: T.bg,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text('声', style: ui(10, color: T.textDim)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: ui(11.5)),
                Text(_shortPath(file), style: ui(9, color: T.textFaint)),
              ],
            ),
          ),
          IconButton(
            tooltip: '用这个声音试听一句',
            icon: const Icon(Icons.play_arrow_rounded, size: 17, color: T.textDim),
            onPressed: () async {
              final err = await widget.onPreview(c);
              if (err != null && mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(err, style: ui(11))));
              }
            },
          ),
          IconButton(
            tooltip: '删除（只删副本，不动原文件）',
            icon: const Icon(Icons.delete_outline, size: 16, color: T.textFaint),
            onPressed: _busy ? null : () => _delete(name),
          ),
        ],
      ),
    );
  }

  String _shortPath(String p) {
    if (p.length <= 46) return p;
    return '…${p.substring(p.length - 44)}';
  }

  Future<void> _upload() async {
    final paths = await pickFiles();
    if (paths.isEmpty) return;
    final path = paths.first;
    final base = path.split(RegExp(r'[/\\]')).last;
    final suggest = base.contains('.') ? base.substring(0, base.lastIndexOf('.')) : base;
    if (!mounted) return;
    final name = await _askName(suggest);
    if (name == null || name.trim().isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.onAdd(name.trim(), path);
      widget.onChanged();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已添加克隆音色「${name.trim()}」', style: ui(11))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('添加失败：$e', style: ui(11))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _askName(String suggest) async {
    final ctrl = TextEditingController(text: suggest);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('给这个声音起个名字', style: ui(13.5, weight: FontWeight.w600)),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                style: ui(12),
                decoration: InputDecoration(
                  hintText: '如：旁白-磁性 / 女主',
                  hintStyle: ui(11.5, color: T.textFaint),
                  isDense: true,
                ),
                onSubmitted: (_) => Navigator.pop(ctx, true),
              ),
              const SizedBox(height: 10),
              Text('合成时这个名字会出现在角色的音色下拉里。',
                  style: ui(10, color: T.textFaint)),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('添加', style: ui(12, color: T.accent))),
        ],
      ),
    );
    final v = ctrl.text;
    ctrl.dispose();
    return ok == true ? v : null;
  }

  Future<void> _delete(String name) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('删除「$name」？', style: ui(13.5, weight: FontWeight.w600)),
        content: Text('只删掉引擎目录里的那份副本，原文件不动。'
            '用到它的角色会回到「未知音色」，需要重新分配。',
            style: ui(11.5, color: T.textDim, height: 1.7)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('删除', style: ui(12, color: T.accent))),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await widget.onRemove(name);
      widget.onChanged();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}
