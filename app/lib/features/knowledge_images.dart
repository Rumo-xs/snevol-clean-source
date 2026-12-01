/// 知识库里的「图片库」：这本书所有插图与封面的来源。
///
/// 图片存 `<书>/images/`，正文里只写相对路径（`images/img001.png`）——
/// 绝对路径一旦换机器就全断，而相对路径跟着书目录走。
library;

import 'dart:io';

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import '../core/touch.dart';
import '../widgets/panel_widgets.dart';

class KnowledgeImagesPanel extends StatefulWidget {
  const KnowledgeImagesPanel({super.key, required this.state});

  final AppState state;

  @override
  State<KnowledgeImagesPanel> createState() => _KnowledgeImagesPanelState();
}

class _KnowledgeImagesPanelState extends State<KnowledgeImagesPanel> {
  List<Map<String, dynamic>> _images = const [];
  bool _loading = true;
  bool _busy = false;
  String? _err;

  String get _pid => widget.state.currentProject?.id ?? '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant KnowledgeImagesPanel old) {
    super.didUpdateWidget(old);
    if (old.state.currentProject?.id != widget.state.currentProject?.id) _load();
  }

  Future<void> _load() async {
    if (_pid.isEmpty) return;
    setState(() => _loading = true);
    try {
      final list = await widget.state.projectImages(_pid);
      if (!mounted) return;
      setState(() {
        _images = list;
        _err = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _err = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(),
        const Divider(height: 1, color: T.border),
        if (_err != null) _errorBar(),
        Expanded(child: _body()),
      ],
    );
  }

  Widget _header() {
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      color: T.surface,
      child: Row(
        children: [
          Text('图片库', style: ui(14, weight: FontWeight.w600)),
          const SizedBox(width: 10),
          Text('插图与封面都从这里出', style: ui(10.5, color: T.textFaint)),
          const SizedBox(width: 14),
          MetaChip('${_images.length} 张', color: T.textFaint),
          const Spacer(),
          PanelButton(
            label: '上传图片',
            icon: Icons.add_photo_alternate_outlined,
            primary: true,
            busy: _busy,
            onTap: _busy ? null : _upload,
          ),
          const SizedBox(width: 6),
          PanelButton(label: '刷新', icon: Icons.refresh, onTap: _load),
        ],
      ),
    );
  }

  Widget _errorBar() => Container(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        color: T.red.withValues(alpha: 0.1),
        child: Row(
          children: [
            Expanded(child: Text('读不到图片库：$_err', style: ui(10.5, color: T.red))),
            PanelButton(label: '重试', icon: Icons.refresh, onTap: _load),
          ],
        ),
      );

  Widget _body() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_images.isEmpty) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.photo_library_outlined, size: 34, color: T.textFaint),
              const SizedBox(height: 14),
              Text('还没有图片', style: ui(13, color: T.textDim)),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _upload,
                icon: const Icon(Icons.add_photo_alternate_outlined, size: 16),
                style: FilledButton.styleFrom(
                  backgroundColor: T.accent,
                  foregroundColor: T.onAccent,
                ),
                label: const Text('上传图片'),
              ),
            ],
          ),
        ),
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 210,
        mainAxisExtent: 224,
        crossAxisSpacing: 14,
        mainAxisSpacing: 14,
      ),
      itemCount: _images.length,
      itemBuilder: (_, i) => _card(_images[i]),
    );
  }

  Widget _card(Map<String, dynamic> img) {
    final path = '${img['path'] ?? ''}';
    final title = '${img['title'] ?? img['id'] ?? ''}';
    return _ImageCard(
      path: path,
      title: title,
      onPreview: () => _preview(img),
      onInsert: () => _insert(img),
      onCover: () => _setCover(img),
      onDelete: () => _delete(img),
    );
  }

  Future<void> _upload() async {
    if (_pid.isEmpty) return;
    final paths = await pickFiles();
    if (paths.isEmpty) return;
    setState(() => _busy = true);
    try {
      final added = await widget.state.addProjectImages(_pid, paths);
      await _load();
      if (!mounted) return;
      widget.state.note('已加入 ${added.length} 张图片');
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('上传失败：$e', style: ui(11))),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _insert(Map<String, dynamic> img) {
    final cid = widget.state.currentChapterId;
    if (cid == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('先在写作页打开一章，再插入插图', style: TextStyle(fontSize: 11))),
      );
      return;
    }
    final title = '${img['title'] ?? ''}';
    final file = '${img['file'] ?? ''}';
    final mark = '![${title.isEmpty ? img['id'] : title}](images/$file)';
    widget.state.insertAtCursor(mark, block: true);
    widget.state.note('已插入到光标处（第 ${cid.replaceFirst('ch', '')} 章）');
  }

  Future<void> _setCover(Map<String, dynamic> img) async {
    try {
      await widget.state.setCoverFromImage(_pid, '${img['id']}');
      if (!mounted) return;
      widget.state.note('已设为这本书的封面');
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('设置封面失败：$e', style: ui(11))),
      );
    }
  }

  Future<void> _delete(Map<String, dynamic> img) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('删除「${img['title'] ?? img['id']}」？',
            style: ui(13.5, weight: FontWeight.w600)),
        content: Text('只删书目录里的这份副本。正文里已经插入的引用会变成断链，'
            '需要手动删掉那一行。',
            style: ui(11.5, color: T.textDim, height: 1.7)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('删除', style: ui(12, color: T.red))),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.state.deleteProjectImage(_pid, '${img['id']}');
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$e', style: ui(11))),
      );
    }
  }

  void _preview(Map<String, dynamic> img) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.72),
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: InteractiveViewer(
                  maxScale: 4,
                  child: Image.file(
                    File('${img['path']}'),
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => Text('图片打不开',
                        style: ui(12, color: T.onAccent)),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 标题来自用户上传文件名，可任意长；不收缩会把「插入」按钮顶出去
                Flexible(
                  child: Text('${img['title'] ?? img['id']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(12, color: const Color(0xFFF5F1E8))),
                ),
                const SizedBox(width: 14),
                TextButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _insert(img);
                  },
                  child: Text('插入本章', style: ui(12, color: T.accent)),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text('关闭', style: ui(12, color: const Color(0xFFF5F1E8))),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ImageCard extends StatefulWidget {
  const _ImageCard({
    required this.path,
    required this.title,
    required this.onPreview,
    required this.onInsert,
    required this.onCover,
    required this.onDelete,
  });

  final String path;
  final String title;
  final VoidCallback onPreview;
  final VoidCallback onInsert;
  final VoidCallback onCover;
  final VoidCallback onDelete;

  @override
  State<_ImageCard> createState() => _ImageCardState();
}

class _ImageCardState extends State<_ImageCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onPreview,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: T.bg,
                        border: Border.all(color: T.inkLine),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Image.file(
                        File(widget.path),
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const Center(
                          child: Icon(Icons.broken_image_outlined,
                              size: 22, color: T.textFaint),
                        ),
                      ),
                    ),
                    if (_hover)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 6),
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [Color(0x00000000), Color(0xB3000000)],
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              _icon(Icons.text_snippet_outlined, '插入本章', widget.onInsert),
                              _icon(Icons.wallpaper_outlined, '设为封面', widget.onCover),
                              _icon(Icons.delete_outline, '删除', widget.onDelete),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(11, color: T.textDim)),
          ],
        ),
      ),
    );
  }

  Widget _icon(IconData icon, String tip, VoidCallback onTap) {
    return Tooltip(
      message: tip,
      child: GestureDetector(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: Touch.on ? 6 : 4),
          child: Icon(icon, size: 15, color: const Color(0xFFF5F1E8)),
        ),
      ),
    );
  }
}
