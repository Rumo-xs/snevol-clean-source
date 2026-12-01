import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'm_ui.dart';

/// 书架（手机第一屏）。
///
/// 一页一事：这里只做"挑一本书"。写作、设定、设置都在别的页。
class LibraryView extends StatefulWidget {
  const LibraryView({super.key, required this.state, required this.onOpenBook});

  final AppState state;
  final VoidCallback onOpenBook;

  @override
  State<LibraryView> createState() => _LibraryViewState();
}

class _LibraryViewState extends State<LibraryView> {
  final _search = TextEditingController();
  String _q = '';
  bool _busy = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<ProjectInfo> get _shown {
    final all = widget.state.projects;
    if (_q.trim().isEmpty) return all;
    final q = _q.trim().toLowerCase();
    return [
      for (final p in all)
        if (p.title.toLowerCase().contains(q) ||
            p.premise.toLowerCase().contains(q) ||
            p.genre.toLowerCase().contains(q))
          p,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.state.projects.fold<int>(0, (a, p) => a + p.totalWords);
    return MPage(
      title: '书架',
      subtitle: widget.state.projects.isEmpty
          ? '空书架'
          : '${widget.state.projects.length} 本 · $total 字',
      // 空书架时不放悬浮按钮：那一屏的主操作已经是中间那颗大按钮，
      // 再加一个 FAB 只会压住空态按钮，而且两个入口做同一件事。
      fab: widget.state.projects.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: _busy ? null : () => _create(context),
              backgroundColor: T.accent,
              foregroundColor: T.onAccent,
              icon: const Icon(Icons.add, size: 22),
              label: Text('新建',
                  style: ui(15, weight: FontWeight.w600, color: T.onAccent)),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.state.status != EngineStatus.ready)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _offline(),
            ),
          _searchField(),
          const SizedBox(height: 8),
          Expanded(child: _list(context)),
        ],
      ),
    );
  }

  Widget _offline() {
    return MCard(
      highlight: true,
      child: Row(
        children: [
          const Icon(Icons.cloud_off, size: 20, color: T.red),
          const SizedBox(width: 10),
          Expanded(
            child: Text(widget.state.statusDetail, style: ui(14, color: T.textDim)),
          ),
        ],
      ),
    );
  }

  Widget _searchField() {
    return SizedBox(
      height: M.tap,
      child: TextField(
        controller: _search,
        onChanged: (v) => setState(() => _q = v),
        style: ui(16),
        textAlignVertical: TextAlignVertical.center,
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: T.surface,
          hintText: '搜书名、类型或一句话前提',
          hintStyle: ui(15, color: T.textFaint),
          prefixIcon: const Icon(Icons.search, size: 20, color: T.textFaint),
          suffixIcon: _q.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.close, size: 18, color: T.textFaint),
                  onPressed: () {
                    _search.clear();
                    setState(() => _q = '');
                  },
                ),
          contentPadding: const EdgeInsets.symmetric(vertical: 12),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(M.radius),
            borderSide: const BorderSide(color: T.inkLine),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(M.radius),
            borderSide: const BorderSide(color: T.inkLine),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(M.radius),
            borderSide: const BorderSide(color: T.accent),
          ),
        ),
      ),
    );
  }

  Widget _list(BuildContext context) {
    final items = _shown;
    if (widget.state.projects.isEmpty) {
      return MEmpty(
        icon: Icons.auto_stories_outlined,
        title: '书架还是空的',
        body: '一本书就是一个目录：正文、角色、伏笔、知识库都在里面。\n先建一本，把第一章写下来。',
        primaryLabel: '写第一本',
        onPrimary: () => _create(context),
      );
    }
    if (items.isEmpty) {
      // 搜索空状态：插图 + 解释 + 建议 + 出口，四样都要
      return MEmpty(
        icon: Icons.search_off,
        title: '没有匹配的书',
        body: '没有书名、类型或前提包含「${_q.trim()}」。\n试试更短的关键词，比如书名里的两个字。',
        primaryLabel: '清除搜索',
        onPrimary: () {
          _search.clear();
          setState(() => _q = '');
        },
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.only(bottom: 96),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, i) => _card(context, items[i]),
    );
  }

  Widget _card(BuildContext context, ProjectInfo p) {
    final current = widget.state.currentProject?.id == p.id;
    final last = p.chapters.isEmpty ? null : p.chapters.last;
    return MCard(
      highlight: current,
      onTap: () => _open(p),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(p.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mSubtitle()),
              ),
              if (current)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text('在读',
                      style: ui(12.5, color: T.accent, weight: FontWeight.w600)),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${p.chapters.length} 章 · ${p.totalWords} 字'
            '${p.genre.isEmpty ? '' : ' · ${p.genre}'}',
            style: mCaption(),
          ),
          if (last != null && last.summary.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '最近：${last.title}——${last.summary}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: mBody(T.textDim, 15),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _open(ProjectInfo p) async {
    if (widget.state.currentProject?.id != p.id) {
      await widget.state.openProject(p.id);
    }
    if (!mounted) return;
    widget.onOpenBook();
  }



  Future<void> _create(BuildContext context) async {
    final title = TextEditingController();
    final premise = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('新建一本', style: mSubtitle()),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: title,
              autofocus: true,
              style: ui(16),
              decoration: const InputDecoration(
                labelText: '书名',
                hintText: '例：退潮',
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: premise,
              maxLines: 3,
              style: ui(16),
              decoration: const InputDecoration(
                labelText: '一句话前提（可留空）',
                hintText: '一个人回乡处理遗物，发现少了一页档案',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消', style: ui(15, color: T.textDim)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('创建', style: ui(15, color: T.accent)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final name = title.text.trim();
    if (name.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.state.createProject(name, premise.text.trim());
      if (!mounted) return;
      widget.onOpenBook();
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('创建失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}
