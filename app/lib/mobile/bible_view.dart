import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import 'm_ui.dart';

/// 设定页：一页只做"看设定"。
///
/// 角色卡、卷、伏笔都从 `ProjectInfo` 来（引擎已经装配好），
/// 这一页不做编辑 —— 编辑属于另一个任务，按规范应该另开页面。
class BibleView extends StatelessWidget {
  const BibleView({super.key, required this.state, this.onBack});

  final AppState state;

  /// 手机上是从写作页推进来的，需要一个返回；平板是侧轨页签，没有返回。
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final book = state.currentProject;
    if (book == null) {
      return MPage(
        title: '设定',
        child: MEmpty(
          icon: Icons.people_outline,
          title: '还没有打开的书',
          body: '设定跟着书走。\n先去「书架」挑一本，再回来看人物与伏笔。',
        ),
      );
    }
    return MPage(
      title: '设定',
      subtitle: '${book.title} · ${book.characters.length} 个角色 · '
          '${book.volumes.length} 卷 · ${book.debts.length} 条伏笔',
      actions: [
        if (onBack != null)
          IconButton(
            tooltip: '返回',
            icon: const Icon(Icons.arrow_back, size: 22, color: T.textDim),
            onPressed: onBack,
          ),
      ],
      child: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: [
          if (book.premise.trim().isNotEmpty) ...[
            _label('前提'),
            MCard(
              child: Text(book.premise.trim(), style: mBody(T.text, 16)),
            ),
            const SizedBox(height: M.gapLg),
          ],
          if (book.volumes.isNotEmpty) ...[
            _label('卷'),
            for (final v in book.volumes) ...[
              MCard(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(v.display, style: ui(16, weight: FontWeight.w600)),
                    if (v.summary.trim().isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(v.summary.trim(), style: mBody(T.textDim, 15)),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: M.gapLg - 8),
          ],
          if (book.characters.isNotEmpty) ...[
            _label('角色'),
            for (final c in book.characters)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: MCard(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: T.accentSoft,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          c.name.isEmpty ? '?' : c.name.characters.first,
                          style: ui(17, weight: FontWeight.w600, color: T.accent),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(c.name, style: ui(16, weight: FontWeight.w600)),
                                if (c.role.isNotEmpty) ...[
                                  const SizedBox(width: 8),
                                  Text(c.role, style: mCaption()),
                                ],
                              ],
                            ),
                            if (c.desc.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(c.desc, style: mBody(T.textDim, 15)),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: M.gapLg - 8),
          ],
          if (book.debts.isNotEmpty) ...[
            _label('伏笔'),
            for (final d in book.debts)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: MCard(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: Row(
                    children: [
                      const Icon(Icons.bookmark_border, size: 18, color: T.textFaint),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(d.name, style: ui(15.5, color: T.text)),
                      ),
                      Text(
                        '${d.planted} → ${d.due}',
                        style: mCaption(),
                      ),
                    ],
                  ),
                ),
              ),
          ],
          if (book.premise.trim().isEmpty &&
              book.characters.isEmpty &&
              book.volumes.isEmpty &&
              book.debts.isEmpty)
            MEmpty(
              icon: Icons.description_outlined,
              title: '这本还没有设定',
              body: '设定在桌面端写好后会跟着书一起过来。\n手机上先专心写正文也可以。',
            ),
        ],
      ),
    );
  }

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
        child: Text(text, style: ui(13, color: T.textFaint, weight: FontWeight.w600)),
      );
}
