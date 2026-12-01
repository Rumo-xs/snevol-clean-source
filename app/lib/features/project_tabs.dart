import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/ink_icons.dart';
import '../core/motion.dart';
import '../core/theme.dart';

/// 项目标签栏：多开的书在这里并排，点一下切过去，点 × 关掉。
///
/// 为什么值得单独一排：这本书写两章、那本书改一段，是长篇写作里最常见的
/// 动作。每次都退回书架再进来，等于把"切换"变成"离开 + 进入"，
/// 而中途的滚动位置、光标、正在跑的 Agent 全丢了。
class ProjectTabs extends StatelessWidget {
  const ProjectTabs({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final tabs = state.openTabs;
    if (tabs.isEmpty) return const SizedBox.shrink();
    final current = state.currentProject?.id ?? '';

    return SizedBox(
      height: 34,
      child: Row(
        children: [
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.zero,
              itemCount: tabs.length,
              separatorBuilder: (_, _) => const SizedBox(width: 4),
              itemBuilder: (_, i) {
                final pid = tabs[i];
                final p = state.projects.where((x) => x.id == pid).firstOrNull;
                return _Tab(
                  title: p?.title ?? pid,
                  active: pid == current,
                  onTap: () {
                    if (pid != current) state.openProject(pid);
                  },
                  onClose: () => state.closeProjectTab(pid),
                );
              },
            ),
          ),
          const SizedBox(width: 4),
          _AddTab(state: state),
        ],
      ),
    );
  }
}

class _Tab extends StatefulWidget {
  const _Tab({
    required this.title,
    required this.active,
    required this.onTap,
    required this.onClose,
  });

  final String title;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  State<_Tab> createState() => _TabState();
}

class _TabState extends State<_Tab> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: M.fast,
          curve: M.curve,
          height: 32,
          constraints: const BoxConstraints(maxWidth: 190),
          padding: const EdgeInsets.only(left: 10, right: 4),
          decoration: BoxDecoration(
            // 选中的那张用纸面白 + 细边，未选中的融进底色 ——
            // 一眼能看出"当前在哪本"，又不会立一排方块抢正文的注意力
            color: active ? T.surfaceAlt : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: active ? T.inkLine : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (active)
                Padding(
                  padding: const EdgeInsets.only(right: 5),
                  child: Container(
                    width: 5,
                    height: 5,
                    decoration:
                        BoxDecoration(color: T.accent, shape: BoxShape.circle),
                  ),
                ),
              Flexible(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(11.5,
                      color: active ? T.text : T.textDim,
                      weight: active ? FontWeight.w600 : FontWeight.w400),
                ),
              ),
              const SizedBox(width: 2),
              // 关闭键只在悬停或选中时出现：一排 × 会让人误以为是导航按钮
              AnimatedOpacity(
                duration: M.fast,
                opacity: _hover || active ? 1 : 0,
                child: InkWell(
                  onTap: widget.onClose,
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: BrushIcon(Icons.close, size: 11, color: T.textFaint),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 末尾的 `+`：选一本没开的书加进来。
class _AddTab extends StatelessWidget {
  const _AddTab({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () async {
        final closable = state.projects
            .where((p) => !state.openTabs.contains(p.id))
            .toList();
        if (closable.isEmpty) return;
        final pid = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            backgroundColor: T.surfaceAlt,
            title: Text('打开项目', style: ui(14, weight: FontWeight.w600)),
            content: SizedBox(
              width: 340,
              height: 320,
              child: ListView.builder(
                itemCount: closable.length,
                itemBuilder: (_, i) => ListTile(
                  dense: true,
                  title: Text(closable[i].title, style: ui(13)),
                  subtitle: Text('${closable[i].chapters.length} 章',
                      style: ui(10.5, color: T.textFaint)),
                  onTap: () => Navigator.pop(ctx, closable[i].id),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text('取消', style: ui(13, color: T.textDim)),
              ),
            ],
          ),
        );
        if (pid != null) await state.openProject(pid);
      },
      borderRadius: BorderRadius.circular(7),
      child: Container(
        width: 30,
        height: 32,
        alignment: Alignment.center,
        child: BrushIcon(Icons.add, size: 15, color: T.textDim),
      ),
    );
  }
}
