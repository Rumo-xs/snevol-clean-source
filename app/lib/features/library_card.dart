/// 书库的一张竖版书卡：上面封面（3:4），下面书名与体量。
///
/// 竖着排是刻意的：横卡只能放下书名和一句简介，读者在书库里找书靠的是
/// "那本红的、上面有个塔的" —— 封面认书比标题快。信息压缩到底部两行，
/// 是给"我写到多少了"留的位置，不跟封面抢。
library;

import 'package:flutter/material.dart';

import '../core/ink_icons.dart';
import '../core/ink_title.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'book_cover.dart';

class BookCard extends StatefulWidget {
  const BookCard({
    super.key,
    required this.project,
    required this.active,
    required this.onOpen,
    required this.onCover,
    required this.onRemoveCover,
    required this.onRename,
    required this.onDelete,
  });

  final ProjectInfo project;
  final bool active;
  final VoidCallback onOpen;

  /// 选一张本地图片当封面。
  final VoidCallback onCover;
  final VoidCallback onRemoveCover;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  State<BookCard> createState() => _BookCardState();
}

class _BookCardState extends State<BookCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOut,
        transform: Matrix4.translationValues(0, _hover ? -3 : 0, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  boxShadow: [
                    BoxShadow(
                      color: T.shadow,
                      blurRadius: _hover ? 20 : 10,
                      offset: Offset(0, _hover ? 8 : 5),
                    ),
                  ],
                ),
                child: CoverFrame(
                  hasImage: p.cover.isNotEmpty,
                  onTap: widget.onOpen,
                  onChangeCover: widget.onCover,
                  onRemoveCover: p.cover.isEmpty ? null : widget.onRemoveCover,
                  cover: BookCover(
                    path: p.cover,
                    title: p.title,
                    genre: p.genre,
                    active: widget.active,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 9),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    p.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: InkTitle.style(14.5, color: T.text).copyWith(height: 1.3),
                  ),
                ),
                _menu(),
              ],
            ),
            const SizedBox(height: 3),
            Row(
              children: [
                Text('${p.chapters.length} 章 · ${p.totalWords} 字',
                    style: number(9.5, color: T.textFaint, weight: FontWeight.w500)),
                if (p.genre.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: T.inkSoft,
                        borderRadius: BorderRadius.circular(3),
                      ),
                      child: Text(p.genre,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9, color: T.textDim)),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _menu() {
    return PopupMenuButton<String>(
      tooltip: '更多',
      padding: EdgeInsets.zero,
      splashRadius: 12,
      position: PopupMenuPosition.under,
      icon: BrushIcon(Icons.more_horiz,
          size: 15, color: _hover ? T.textDim : T.textFaint),
      onSelected: (v) {
        switch (v) {
          case 'cover':
            widget.onCover();
          case 'remove-cover':
            widget.onRemoveCover();
          case 'rename':
            widget.onRename();
          case 'delete':
            widget.onDelete();
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(value: 'cover', height: 34, child: Text('换封面…')),
        if (widget.project.cover.isNotEmpty)
          const PopupMenuItem(value: 'remove-cover', height: 34, child: Text('移除封面')),
        const PopupMenuDivider(height: 6),
        const PopupMenuItem(value: 'rename', height: 34, child: Text('重命名')),
        const PopupMenuItem(
          value: 'delete',
          height: 34,
          child: Text('删除', style: TextStyle(color: T.red)),
        ),
      ],
    );
  }
}
