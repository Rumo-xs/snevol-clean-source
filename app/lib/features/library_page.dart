import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/motion.dart';
import '../core/native_bridge.dart';
import 'writing_dialogs.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../core/ink_icons.dart';
import '../widgets/page_header.dart';
import 'integrity_dialog.dart';
import 'library_card.dart';

class LibraryPage extends StatelessWidget {
  const LibraryPage({super.key, required this.state, required this.onOpenStudio});

  final AppState state;
  final VoidCallback onOpenStudio;

  @override
  Widget build(BuildContext context) {
    final projects = state.projects;
    return Column(
      children: [
        PageHeader(
          title: '书库',
          meta: '${projects.length} 本',
          trailing: [
            HeaderAction(
              label: '刷新',
              icon: Icons.refresh,
              onTap: state.loadProjects,
            ),
            HeaderAction(
              label: '体检',
              icon: Icons.health_and_safety_outlined,
              onTap: () => showIntegrityDialog(context, state),
            ),
            HeaderAction(
              label: '导入电子书',
              icon: Icons.upload_file,
              onTap: () => showImportDialog(context, state),
            ),
            HeaderAction(
              label: '新建长篇',
              icon: Icons.add,
              primary: true,
              onTap: () => _create(context),
            ),
          ],
        ),
        Expanded(
          child: projects.isEmpty
              ? _empty(context)
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(22, 20, 22, 40),
                  // 竖版书卡：宽 250 的格子，封面按 3:4 撑满上部，下沿留给书名
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 250,
                    mainAxisExtent: 400,
                    crossAxisSpacing: 18,
                    mainAxisSpacing: 20,
                  ),
                  itemCount: projects.length,
                  itemBuilder: (_, i) {
                    final p = projects[i];
                    return FadeSlideIn(
                      delay: Duration(milliseconds: 30 * (i % 8)),
                      child: BookCard(
                        project: p,
                        active: state.currentProject?.id == p.id,
                        onOpen: () => _open(context, p),
                        onCover: () => _pickCover(context, p),
                        onRemoveCover: () => _removeCover(context, p),
                        onRename: () => _renameDialog(context, p),
                        onDelete: () => _deleteDialog(context, p),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<void> _create(BuildContext context) async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => const _NewProjectDialog(),
    );
    if (result == null) return;
    try {
      await state.createProject(result.$1, result.$2);
      onOpenStudio();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e', style: ui(12))));
      }
    }
  }

  Widget _empty(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const BrushIcon(Icons.auto_stories_outlined, size: 40, color: T.textFaint),
            const SizedBox(height: 16),
            Text('还没有长篇', style: ui(14, color: T.textDim)),
            const SizedBox(height: 8),
            Text(
              '一本书一个项目目录，正文、角色卡、章节摘要各自独立。\n'
              '生成时只喂大纲和摘要，不会把全文丢给模型。',
              textAlign: TextAlign.center,
              style: ui(11.5, color: T.textFaint, height: 1.9),
            ),
            const SizedBox(height: 18),
            FilledButton(
              onPressed: () => _create(context),
              style: FilledButton.styleFrom(
                backgroundColor: T.accent,
                foregroundColor: T.onAccent,
              ),
              child: const Text('新建长篇'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _renameDialog(BuildContext context, ProjectInfo p) async {
    final ctrl = TextEditingController(text: p.title);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('重命名', style: ui(14, weight: FontWeight.w600)),
        content: SizedBox(
          width: 360,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            style: ui(12.5),
            decoration: const InputDecoration(hintText: '书名（也是目录名）'),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: Text('保存', style: ui(12, color: T.accent, weight: FontWeight.w600)),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || name.trim() == p.title) return;
    try {
      await state.renameProject(p.id, name.trim());
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('重命名失败：$e', style: ui(12))),
      );
    }
  }

  /// 删除确认。**默认焦点在「取消」上**，回车不会误删。
  /// 引擎把整本目录移进 `<home>/trash`，所以这里敢说"可找回"。
  Future<void> _deleteDialog(BuildContext context, ProjectInfo p) async {
    // 菜单收起后原 context 可能已经 deactivated，找根 Navigator 更稳
    final nav = Navigator.of(context, rootNavigator: true);
    final ok = await showDialog<bool>(
      context: nav.context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('删除《${p.title}》？', style: ui(14, weight: FontWeight.w600)),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('正文、角色、知识库、会话记录会一起移出书库。',
                  style: ui(12, color: T.textDim, height: 1.7)),
              const SizedBox(height: 8),
              Text('不会立即销毁：整本目录会挪到 运行态/trash 下，'
                  '确认不要了再自己清。',
                  style: ui(11, color: T.textFaint, height: 1.6)),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除', style: ui(12, color: T.red, weight: FontWeight.w600)),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    try {
      await state.deleteProject(p.id);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已移出书库：${p.title}', style: ui(12))),
      );
    } catch (e, st) {
      // 把真实原因打出来：黑框里那句被 "Exception: " 一裹就看不出来了
      debugPrint('删除失败(pid=${p.id}): $e');
      debugPrint('$st');
      if (!context.mounted) return;
      final msg = '$e'.replaceFirst('Exception: ', '');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$msg', style: ui(12))),
      );
    }
  }

  Future<void> _open(BuildContext context, ProjectInfo p) async {
    // 打不开必须说话：之前这里把异常吞了，点书像点了块木头
    try {
      await state.openProject(p.id);
      onOpenStudio();
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打开《${p.title}》失败：$e', style: ui(12))),
      );
    }
  }

  /// 选封面：直接复用系统文件选择（桌面走原生对话框，安卓走 SAF）。
  ///
  /// 只取第一张 —— 封面是一张图，多选没有意义；但用户可能一次选了好几张，
  /// 这里不报错，按"选的第一张"处理。
  Future<void> _pickCover(BuildContext context, ProjectInfo p) async {
    final paths = await pickFiles();
    if (paths.isEmpty) return;
    try {
      await state.setProjectCover(p.id, paths.first);
      if (!context.mounted) return;
      state.note('已更新《${p.title}》的封面');
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('设置封面失败：$e', style: ui(12))),
      );
    }
  }

  Future<void> _removeCover(BuildContext context, ProjectInfo p) async {
    try {
      await state.removeProjectCover(p.id);
      if (!context.mounted) return;
      state.note('已移除《${p.title}》的封面');
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('移除失败：$e', style: ui(12))),
      );
    }
  }
}

class _NewProjectDialog extends StatefulWidget {
  const _NewProjectDialog();

  @override
  State<_NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<_NewProjectDialog> {
  final _title = TextEditingController();
  final _premise = TextEditingController();

  @override
  void dispose() {
    _title.dispose();
    _premise.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: T.surfaceAlt,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(T.radius),
        side: const BorderSide(color: T.border),
      ),
      title: Text('新建长篇', style: ui(15, weight: FontWeight.w600)),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('书名', style: ui(11, color: T.textDim)),
            const SizedBox(height: 5),
            TextField(
              controller: _title,
              autofocus: true,
              style: ui(13),
              decoration: const InputDecoration(hintText: '例如：归墟'),
            ),
            const SizedBox(height: 14),
            Text('一句话故事前提（会作为全书锚点反复喂给模型）',
                style: ui(11, color: T.textDim)),
            const SizedBox(height: 5),
            TextField(
              controller: _premise,
              maxLines: 3,
              style: ui(12.5, height: 1.6),
              decoration: const InputDecoration(
                hintText: '谁，在什么处境下，被什么逼着，要付出什么代价',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: ui(13, color: T.textDim)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: T.accent),
          onPressed: () {
            if (_title.text.trim().isEmpty) return;
            Navigator.of(context).pop((_title.text.trim(), _premise.text.trim()));
          },
          child: const Text('创建', style: TextStyle(color: T.onAccent)),
        ),
      ],
    );
  }
}


/// 新建长篇（欢迎页与书库共用）。
Future<void> showNewProject(BuildContext context, AppState state,
    {VoidCallback? onCreated}) async {
  final result = await showDialog<(String, String)>(
    context: context,
    builder: (_) => const _NewProjectDialog(),
  );
  if (result == null) return;
  await state.createProject(result.$1, result.$2);
  onCreated?.call();
}
