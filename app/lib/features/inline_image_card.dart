/// 正文里的一块插图：占真实版面，不是一行高的小条。
///
/// 它是覆盖层而不是真插图 —— 正文是纯文本 `EditableText`，接受不了 `WidgetSpan`。
/// 所以「图片能占多大」由**正文紧跟标记的空行数**决定：用户多按几次回车图就更高，
/// 空间不够时自动压缩并提示，绝不越过那几行去压下面的正文。
library;

import 'dart:io';

import 'package:flutter/material.dart';

import '../core/theme.dart';

/// 占版面的图片卡片：盖住 markdown 明文 + 它为正文留出的那几行空。
///
/// 高度由「正文里紧跟标记的空行数」决定，不是写死的 —— 用户多按几次回车，
/// 图就更高（这就是纯文本内核里能做到的"排版"）。空间不够时自动压缩并给出提示，
/// 绝不越过空行去压下面的正文。
class ImageCard extends StatefulWidget {
  const ImageCard({
    super.key,
    required this.path,
    required this.title,
    required this.width,
    required this.align,
    required this.tight,
    required this.blanks,
    required this.onPreview,
    required this.onChange,
    required this.onDelete,
    required this.onPad,
  });

  final String path;
  final String title;
  final int width;
  final String align;
  final bool tight;
  final int blanks;
  final VoidCallback onPreview;
  final void Function(int w, String align) onChange;
  final VoidCallback onDelete;

  /// 给旧插图补足留白（早期插入的图后面没有空行，只能压成一条）
  final VoidCallback onPad;

  @override
  State<ImageCard> createState() => _ImageCardState();
}

class _ImageCardState extends State<ImageCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final ok = widget.path.isNotEmpty && File(widget.path).existsSync();
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onPreview,
        child: Container(
          decoration: BoxDecoration(
            color: T.bg,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: _hover ? T.accent : T.inkLineFaint),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (ok)
                Image.file(File(widget.path), fit: BoxFit.contain)
              else
                Center(
                  child: Text(
                    '图片缺失：${widget.path}',
                    style: ui(10, color: T.textFaint),
                  ),
                ),
              // 题注压在底部：不额外占高度，也不挡图
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 3, 6, 3),
                  color: const Color(0xE6FFFFFF),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          widget.title.isEmpty ? '插图' : widget.title,
                          style: ui(9.5, color: T.textDim),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (widget.tight)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Text(
                            '空行不足，回车可加高',
                            style: ui(9, color: T.textFaint),
                          ),
                        ),
                      Text(
                        '${widget.width}% · ${switch (widget.align) {
                          'left' => '左',
                          'right' => '右',
                          _ => '中',
                        }}',
                        style: ui(9, color: T.textFaint),
                      ),
                      PopupMenuButton<String>(
                        tooltip: '图片排版',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 24),
                        icon: const Icon(
                          Icons.more_horiz,
                          size: 13,
                          color: T.textFaint,
                        ),
                        onSelected: (v) {
                          if (v.startsWith('w:')) {
                            widget.onChange(
                              int.parse(v.substring(2)),
                              widget.align,
                            );
                          }
                          if (v.startsWith('a:')) {
                            widget.onChange(widget.width, v.substring(2));
                          }
                          if (v == 'delete') widget.onDelete();
                          if (v == 'preview') widget.onPreview();
                          if (v == 'pad') widget.onPad();
                        },
                        itemBuilder: (_) => [
                          const PopupMenuItem(
                            value: 'preview',
                            child: Text('查看大图'),
                          ),
                          const PopupMenuDivider(),
                          for (final w in [40, 60, 80, 100])
                            PopupMenuItem(value: 'w:$w', child: Text('宽度 $w%')),
                          const PopupMenuDivider(),
                          for (final a in ['left', 'center', 'right'])
                            PopupMenuItem(
                              value: 'a:$a',
                              child: Text(
                                '对齐 ${switch (a) {
                                  'left' => '左',
                                  'right' => '右',
                                  _ => '居中',
                                }}',
                              ),
                            ),
                          const PopupMenuDivider(),
                          const PopupMenuItem(
                            value: 'delete',
                            child: Text('从正文移除'),
                          ),
                        ],
                      ),
                    ],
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
