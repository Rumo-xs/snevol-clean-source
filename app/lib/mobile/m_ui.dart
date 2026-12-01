import 'package:flutter/material.dart';

import '../core/theme.dart';

/// 移动端的尺度。
///
/// 视频笔记里最容易犯的错是「屏幕变小，字号跟着缩」。这里反过来钉死：
/// 正文 17（iOS 基准）、标题 24，间距比桌面更松，点击区不小于 48。
/// 全应用只用 4 级字号（24 / 20 / 17 / 13）+ 2 个字重，层级靠透明度分。
class M {
  M._();

  static const double pad = 20; // 页面左右留白
  static const double gap = 12; // 常规间距
  static const double gapLg = 20; // 段落间距
  static const double tap = 48; // 最小点击区
  static const double radius = 14; // 卡片圆角
  static const double body = 17; // 正文基准
  static const double caption = 13;
  static const double title = 24;
  static const double subtitle = 20;
}

TextStyle mTitle([Color? c]) =>
    ui(M.title, weight: FontWeight.w600, color: c ?? T.text, height: 1.25);

TextStyle mSubtitle([Color? c]) =>
    ui(M.subtitle, weight: FontWeight.w600, color: c ?? T.text, height: 1.3);

TextStyle mBody([Color? c, double size = M.body]) =>
    ui(size, color: c ?? T.text, height: 1.65);

TextStyle mCaption([Color? c]) =>
    ui(M.caption, color: c ?? T.textFaint, height: 1.45);

/// 一页。**所有内容的顶部让位都在这里做**（`SafeArea(top: true)`）。
///
/// 「不要侵占通知栏」不是某一个页面的事：只要有一个页面自己写 Scaffold，
/// 就有机会忘掉。所以移动端所有页面都必须经过这个壳。
class MPage extends StatelessWidget {
  const MPage({
    super.key,
    this.title,
    this.subtitle,
    this.actions = const [],
    this.child,
    this.fab,
    this.padded = true,
    this.headerTrailing,
  });

  final String? title;
  final String? subtitle;
  final List<Widget> actions;
  final Widget? child;
  final Widget? fab;
  final bool padded;
  final Widget? headerTrailing;

  @override
  Widget build(BuildContext context) {
    final hasHeader = title != null;
    return Scaffold(
      backgroundColor: T.bg,
      floatingActionButton: fab,
      // top: true 是硬要求；bottom: false 交给外层底栏/键盘自己处理，
      // 否则列表底部会多出一条无意义的空白。
      body: SafeArea(
        top: true,
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasHeader)
              Padding(
                padding: const EdgeInsets.fromLTRB(M.pad, 10, M.pad - 8, 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title!, style: mTitle()),
                          if (subtitle != null && subtitle!.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(subtitle!, style: mCaption()),
                            ),
                        ],
                      ),
                    ),
                    ?headerTrailing,
                    ...actions,
                  ],
                ),
              ),
            Expanded(
              child: padded
                  ? Padding(
                      // 有 FAB 时留出它的高度：不然空状态里的次要按钮会被压在
                      // 悬浮按钮下面（真机截图上入口正好被盖住）。
                      padding: EdgeInsets.fromLTRB(
                          M.pad, 0, M.pad, fab == null ? 0 : 88),
                      child: child ?? const SizedBox.shrink(),
                    )
                  : (child ?? const SizedBox.shrink()),
            ),
          ],
        ),
      ),
    );
  }
}

/// 空状态。两种都要有：**首次使用**（指向主操作）与**搜索无结果**
/// （解释 + 建议 + 出口）。
class MEmpty extends StatelessWidget {
  const MEmpty({
    super.key,
    required this.icon,
    required this.title,
    required this.body,
    this.primaryLabel,
    this.onPrimary,
    this.secondaryLabel,
    this.onSecondary,
  });

  final IconData icon;
  final String title;
  final String body;
  final String? primaryLabel;
  final VoidCallback? onPrimary;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 40),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight - 80),
          child: Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    color: T.surface,
                    shape: BoxShape.circle,
                    border: Border.all(color: T.inkLine),
                  ),
                  child: Icon(icon, size: 40, color: T.textFaint),
                ),
                const SizedBox(height: 22),
                Text(title, style: mSubtitle(), textAlign: TextAlign.center),
                const SizedBox(height: 10),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text(body,
                      style: mBody(T.textDim, 15),
                      textAlign: TextAlign.center),
                ),
                const SizedBox(height: 26),
                if (primaryLabel != null)
                  SizedBox(
                    height: M.tap,
                    child: FilledButton(
                      onPressed: onPrimary,
                      style: FilledButton.styleFrom(
                        backgroundColor: T.accent,
                        foregroundColor: T.onAccent,
                        padding: const EdgeInsets.symmetric(horizontal: 28),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                      child: Text(primaryLabel!,
                          style: ui(16, weight: FontWeight.w600, color: T.onAccent)),
                    ),
                  ),
                if (secondaryLabel != null) ...[
                  const SizedBox(height: 6),
                  SizedBox(
                    height: M.tap,
                    child: TextButton(
                      onPressed: onSecondary,
                      child: Text(secondaryLabel!,
                          style: ui(15, color: T.textDim)),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 卡片。规范里只允许 4 种构建模块，卡片是最重要的那个 ——
/// 但**不允许卡片套卡片**，所以这个组件刻意不带"内容里再放卡片"的口子。
class MCard extends StatelessWidget {
  const MCard({
    super.key,
    required this.child,
    this.onTap,
    this.padding = const EdgeInsets.all(16),
    this.highlight = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsets padding;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final body = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: highlight ? T.surfaceAlt : T.surface,
        borderRadius: BorderRadius.circular(M.radius),
        border: Border.all(color: highlight ? T.borderStrong : T.inkLine),
      ),
      child: child,
    );
    if (onTap == null) return body;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(M.radius),
        child: body,
      ),
    );
  }
}
