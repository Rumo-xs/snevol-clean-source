/// 书的封面：一张竖方形的图，或者一个"用书名排出来的"占位。
///
/// 没有封面时不留白框 —— 空白会让人以为图加载失败。这里用书名本身当封面：
/// 毛笔字、竖排留白、一道淡朱砂线，至少一眼能认出是哪本。
library;

import 'dart:io';

import 'package:flutter/material.dart';

import '../core/ink_title.dart';
import '../core/theme.dart';

class BookCover extends StatelessWidget {
  const BookCover({
    super.key,
    required this.path,
    required this.title,
    this.genre = '',
    this.active = false,
    this.radius = 7,
  });

  final String path;
  final String title;
  final String genre;
  final bool active;
  final double radius;

  bool get hasImage => path.isNotEmpty && File(path).existsSync();

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(
            color: active ? T.accent.withValues(alpha: 0.55) : T.inkLine,
          ),
          borderRadius: BorderRadius.circular(radius),
        ),
        child: hasImage ? _image() : _placeholder(),
      ),
    );
  }

  Widget _image() {
    return Stack(
      fit: StackFit.expand,
      children: [
        Image.file(
          File(path),
          fit: BoxFit.cover,
          filterQuality: FilterQuality.medium,
          errorBuilder: (_, _, _) => _placeholder(),
        ),
        // 底部压一层极淡的暗角：图片本身可能很亮，贴到纸色背景上会"飘"
        IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black.withValues(alpha: 0.02),
                  Colors.black.withValues(alpha: 0.10),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _placeholder() {
    // 书名越长字号越小，避免三行还放不下一个字
    final size = title.length <= 5
        ? 26.0
        : title.length <= 9
            ? 21.0
            : title.length <= 14
                ? 17.0
                : 14.0;
    return Container(
      decoration: const BoxDecoration(gradient: T.panelGradient),
      child: Stack(
        children: [
          // 一道斜着的淡色，让纯色块不至于太平
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Colors.white.withValues(alpha: 0.35),
                    Colors.transparent,
                    T.inkSoft.withValues(alpha: 0.25),
                  ],
                  stops: const [0.0, 0.55, 1.0],
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 26, 18, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(width: 22, height: 2, color: T.accent.withValues(alpha: 0.5)),
                const SizedBox(height: 12),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      title,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: InkTitle.style(size, color: T.text).copyWith(height: 1.35),
                    ),
                  ),
                ),
                if (genre.isNotEmpty)
                  Text(genre,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(9.5, color: T.textFaint)),
                const SizedBox(height: 2),
                Text('暂无封面', style: ui(9, color: T.textFaint.withValues(alpha: 0.8))),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 封面外框：负责 hover 态与右下角的「换封面」按钮。
///
/// 单独一层是因为 BookCover 要保持纯展示 —— 图片库、卡片、对话框里
/// 都要复用它，那些地方不需要 hover 按钮。
class CoverFrame extends StatefulWidget {
  const CoverFrame({
    super.key,
    required this.cover,
    required this.onTap,
    this.onChangeCover,
    this.onRemoveCover,
    this.hasImage = false,
  });

  final Widget cover;
  final VoidCallback onTap;

  /// 为空表示不提供换封面入口（比如只读场景）。
  final VoidCallback? onChangeCover;
  final VoidCallback? onRemoveCover;
  final bool hasImage;

  @override
  State<CoverFrame> createState() => _CoverFrameState();
}

class _CoverFrameState extends State<CoverFrame> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.cover,
            if (_hover && widget.onChangeCover != null)
              Positioned(
                right: 8,
                bottom: 8,
                child: Row(
                  children: [
                    if (widget.hasImage && widget.onRemoveCover != null)
                      _pill(
                        icon: Icons.delete_outline,
                        tip: '移除封面（不删原图）',
                        onTap: widget.onRemoveCover!,
                      ),
                    if (widget.hasImage && widget.onRemoveCover != null)
                      const SizedBox(width: 6),
                    _pill(
                      icon: Icons.image_outlined,
                      tip: widget.hasImage ? '换一张封面' : '设置封面',
                      onTap: widget.onChangeCover!,
                      label: widget.hasImage ? null : '设封面',
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _pill({
    required IconData icon,
    required String tip,
    required VoidCallback onTap,
    String? label,
  }) {
    return Tooltip(
      message: tip,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 26,
          padding: EdgeInsets.symmetric(horizontal: label == null ? 7 : 9),
          decoration: BoxDecoration(
            color: const Color(0xE62A2723),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: const Color(0xFFF5F1E8)),
              if (label != null) ...[
                const SizedBox(width: 4),
                Text(label, style: ui(10, color: const Color(0xFFF5F1E8))),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
