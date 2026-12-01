import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import 'knowledge_page.dart';
import 'skills_page.dart';
import '../core/ink_icons.dart';

/// 知识库 / 技能包做成编辑器里的弹框，而不是左侧导航的一级页面。
///
/// 理由：这两块是「写这一章时临时要翻的东西」，不是独立工作区。做成顶栏按钮 +
/// 弹框，不打断当前章节的上下文；关掉就回到正文，不用在页面间来回切。
Future<void> showKnowledgeDialog(BuildContext context, AppState state,
    {String? docId}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.30),
    builder: (_) => _ResourceDialog(
      icon: Icons.local_library_outlined,
      title: '知识库',
      subtitle: '资料是依据，不是剧情',
      child: KnowledgePage(state: state, embedded: true, initialDocId: docId),
    ),
  );
}

Future<void> showSkillsDialog(BuildContext context, AppState state) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.30),
    builder: (_) => _ResourceDialog(
      icon: Icons.extension_outlined,
      title: '技能包',
      subtitle: 'SKILL.md 标准协议 · 渐进披露',
      child: SkillsPage(state: state, embedded: true),
    ),
  );
}

class _ResourceDialog extends StatelessWidget {
  const _ResourceDialog({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // 用屏宽算尺寸而不是写死：小窗口下也要留出边距，不能被弹框顶穿
    final size = MediaQuery.sizeOf(context);
    final w = (size.width - 56).clamp(360.0, 1180.0);
    final h = (size.height - 56).clamp(320.0, 780.0);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(28),
      child: SizedBox(
        width: w,
        height: h,
        child: Container(
          decoration: BoxDecoration(
            color: T.bg,
            borderRadius: BorderRadius.circular(T.radius),
            border: Border.all(color: T.inkLine),
            boxShadow: const [
              BoxShadow(color: Color(0x66000000), blurRadius: 28, offset: Offset(0, 10)),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              Container(
                height: 46,
                padding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
                color: T.surface,
                child: Row(
                  children: [
                    BrushIcon(icon, size: 16, color: T.accent),
                    const SizedBox(width: 8),
                    Text(title, style: ui(13.5, weight: FontWeight.w600)),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(10.5, color: T.textFaint)),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      tooltip: '关闭（Esc）',
                      iconSize: 17,
                      color: T.textFaint,
                      hoverColor: T.surfaceHover,
                      splashRadius: 16,
                      icon: const BrushIcon(Icons.close),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: T.border),
              Expanded(child: child),
            ],
          ),
        ),
      ),
    );
  }
}
