import 'package:flutter/material.dart';

import '../core/ink_icons.dart';
import '../core/ink_title.dart';
import '../core/theme.dart';

/// 页面顶栏：四个 tab 共用同一个尺寸和同一支笔。
///
/// 之前每页各写一套 —— 书库 58/22、模型厂商 58/22、蓝图 52/20、写作台 64/14，
/// 字号 15/15/14，切 tab 时标题会"跳"一下。现在统一从这里取：
/// 固定高度、固定左内边距、固定字号，标题一律毛笔字。
class PageHeader extends StatelessWidget {
  const PageHeader({
    super.key,
    this.title = '',
    this.meta,
    this.trailing = const [],
    this.leading,
    this.titleTrailing,
    this.showDivider = true,
  });

  /// 所有页面共用，改这一个值就是改全站
  static const double height = 58;
  static const double padLeft = 22;
  static const double titleSize = 20;

  /// 空串表示这行只当工具栏用（子标签已经写明了页面名时不重复一遍）
  final String title;

  /// 标题右边的一行摘要（书名、数量、统计……），不要塞成第二个标题
  final String? meta;

  /// 右侧操作区，按顺序排，中间自动留 6px
  final List<Widget> trailing;

  /// 标题左边的小构件（比如写作台那道"当前稿件"竖条）
  final Widget? leading;

  /// 紧贴标题的小标记（未保存圆点之类）
  final Widget? titleTrailing;

  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      padding: const EdgeInsets.only(left: padLeft, right: 14),
      decoration: BoxDecoration(
        color: T.surface,
        border: showDivider
            ? const Border(bottom: BorderSide(color: T.inkLineFaint))
            : null,
      ),
      child: Row(
        children: [
          // 左边一组（竖条 + 标题 + 摘要）整体占住剩余宽度，
          // 右边按钮永远靠右。不这么写的话，长标题会和 Spacer 抢空间，
          // 要么溢出（黄黑斜纹），要么明明有地方却被提前截断。
          Expanded(
            child: Row(
              children: [
                if (leading != null) ...[leading!, const SizedBox(width: 12)],
                if (title.isNotEmpty)
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: InkTitle.style(titleSize, color: T.text),
                    ),
                  ),
                if (titleTrailing != null) ...[
                  const SizedBox(width: 6),
                  titleTrailing!,
                ],
                if (meta != null && meta!.isNotEmpty) ...[
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      meta!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(11.5, color: T.textFaint),
                    ),
                  ),
                ],
              ],
            ),
          ),
          // **trailing 必须整体可收缩**：编辑器顶栏有 6 个按钮（页签/审阅/
          // 历史/更多/保存，窄屏再加两个字号），在 1280dp 平板上这一排
          // 会超出固定 58 高的 Row → 右端出现黄黑斜纹 OVERFLOW（用户截图）。
          // 这里给一层 Flexible + ClipRect：按钮自身不缩（点了会错位），
          // 放不下的从右边裁掉；真需要时用 _MoreMenu 里的入口，不丢功能。
          if (trailing.isNotEmpty)
            Flexible(
              child: ClipRect(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < trailing.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      trailing[i],
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 顶栏里的轻按钮：高度固定 30，和 PageHeader 的基线对齐。
class HeaderAction extends StatelessWidget {
  const HeaderAction({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final fg = primary ? T.onAccent : (onTap == null ? T.textFaint : T.textDim);
    return SizedBox(
      height: 30,
      child: Material(
        color: primary ? const Color(0xFF2A2723) : Colors.transparent,
        borderRadius: BorderRadius.circular(5),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(5),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(5),
              border: primary
                  ? null
                  : Border.all(
                      color: onTap == null ? T.inkLineFaint : T.inkLine),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  BrushIcon(icon!, size: 14, color: fg),
                  const SizedBox(width: 6),
                ],
                Text(label, style: ui(11.5, color: fg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
