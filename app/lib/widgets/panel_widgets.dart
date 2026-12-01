import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 面板通用小件。知识库页与技能页共用，避免两页各写一套长得不一样的按钮。
///
/// 三档强调度，全站只用这三档：
///   - [PanelEmphasis.primary]  深墨底浅字，一屏最多一个（"新建资料"这类）
///   - [PanelEmphasis.outline]  描边，常规动作（"导入""刷新"）
///   - [PanelEmphasis.ghost]    无边框，只有字，次要动作（"重建索引"）
///
/// 以前 primary 是"浅底 + 朱砂边"，视觉重量和 outline 差不多，
/// 一屏三个按钮时看不出谁是主操作 —— 现在改成实心深底。
enum PanelEmphasis { primary, outline, ghost }

enum PanelSize {
  /// 24 高，用于详情页工具栏那种一行放五个的地方
  compact,

  /// 28 高，页面级按钮
  normal,
}

class PanelButton extends StatefulWidget {
  const PanelButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = false,
    this.danger = false,
    this.busy = false,
    this.emphasis,
    this.size = PanelSize.normal,
    this.plainIcon = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;

  /// 兼容旧调用：等价于 emphasis = primary
  final bool primary;
  final bool danger;
  final bool busy;
  final PanelEmphasis? emphasis;
  final PanelSize size;

  /// 用真图标而不是笔触汉字（播放/刷新这类动作必须一眼认得出）。
  final bool plainIcon;

  @override
  State<PanelButton> createState() => _PanelButtonState();
}

class _PanelButtonState extends State<PanelButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null && !widget.busy;
    final emphasis = widget.emphasis ??
        (widget.primary ? PanelEmphasis.primary : PanelEmphasis.outline);
    final compact = widget.size == PanelSize.compact;
    final h = compact ? 24.0 : 28.0;
    final fs = compact ? 10.5 : 11.5;

    late Color bg;
    late Color fg;
    Color? border;

    switch (emphasis) {
      case PanelEmphasis.primary:
        bg = enabled
            ? (_hover ? const Color(0xFF3A352E) : const Color(0xFF2A2723))
            : T.inkSoft;
        fg = enabled ? const Color(0xFFF5F1E8) : T.textFaint;
        border = null;
      case PanelEmphasis.outline:
        bg = _hover && enabled ? T.surfaceHover : Colors.transparent;
        fg = widget.danger ? T.red : (enabled ? T.textDim : T.textFaint);
        border = widget.danger
            ? T.red.withValues(alpha: enabled ? 0.45 : 0.2)
            : T.border;
      case PanelEmphasis.ghost:
        bg = _hover && enabled ? T.surfaceHover : Colors.transparent;
        fg = widget.danger ? T.red : (enabled ? T.textDim : T.textFaint);
        border = null;
    }

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: enabled ? widget.onTap : null,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          height: h,
          padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(T.radiusSm),
            border: border == null ? null : Border.all(color: border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.busy)
                SizedBox(
                  width: compact ? 10 : 11,
                  height: compact ? 10 : 11,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.4,
                    color: emphasis == PanelEmphasis.primary
                        ? const Color(0xFFF5F1E8)
                        : T.accent,
                  ),
                )
              else if (widget.icon != null)
                widget.plainIcon
                    ? Icon(widget.icon, size: compact ? 13 : 14, color: fg)
                    : BrushIcon(widget.icon, size: compact ? 13 : 14, color: fg),
              if (widget.icon != null || widget.busy) SizedBox(width: compact ? 4 : 5),
              Text(
                widget.label,
                style: ui(fs,
                    color: fg,
                    weight: emphasis == PanelEmphasis.primary
                        ? FontWeight.w600
                        : FontWeight.w400),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 方角图标按钮：左栏搜索行、条目悬浮操作这类地方用。
///
/// 不用 Material 的 IconButton：它是圆角水波纹 + 48 最小点击区，
/// 塞进 28 高的一行里既撑高又和周围的方角控件不搭。
class PanelIconButton extends StatefulWidget {
  const PanelIconButton({
    super.key,
    required this.icon,
    required this.tip,
    required this.onTap,
    this.active = false,
    this.size = 28,
    this.iconSize = 15,
    this.color,
    this.plain = false,
  });

  final IconData icon;
  final String tip;
  final VoidCallback? onTap;
  final bool active;
  final double size;
  final double iconSize;
  final Color? color;

  /// 用真图标而不是笔触汉字。
  ///
  /// BrushIcon 会把 Icons.play_arrow 之类映射成一个汉字（"行"），
  /// 放在段行里三个汉字并排，谁也看不出哪个是播放。
  /// 播放/编辑这类**动作**图标必须保持图形语义。
  final bool plain;

  @override
  State<PanelIconButton> createState() => _PanelIconButtonState();
}

class _PanelIconButtonState extends State<PanelIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final base = widget.color ??
        (widget.active ? T.accent : (enabled ? T.textDim : T.textFaint));
    return Tooltip(
      message: widget.tip,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: enabled ? widget.onTap : null,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 110),
            width: widget.size,
            height: widget.size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: widget.active
                  ? T.accent.withValues(alpha: 0.10)
                  : (_hover && enabled ? T.surfaceHover : Colors.transparent),
              borderRadius: BorderRadius.circular(T.radiusSm),
            ),
            child: widget.plain
                ? Icon(widget.icon,
                    size: widget.iconSize,
                    color: widget.active ? T.accent : (_hover ? T.text : base))
                : BrushIcon(widget.icon,
                    size: widget.iconSize,
                    color: widget.active || _hover ? (widget.active ? T.accent : base) : base),
          ),
        ),
      ),
    );
  }
}


/// 侧栏里的「一种资源」入口：图标 + 名字 + 一句说明，整块可点。
///
/// 和普通条目区别开的方式不是加粗，而是**给一块底色和边框** ——
/// 资料条目是一条流水，入口是一个抽屉，两者不该长得一样。
class PanelEntry extends StatefulWidget {
  const PanelEntry({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle = '',
    this.trailing = '',
    this.selected = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String trailing;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<PanelEntry> createState() => _PanelEntryState();
}

class _PanelEntryState extends State<PanelEntry> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final on = widget.selected;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
          decoration: BoxDecoration(
            color: on
                ? T.accent.withValues(alpha: 0.07)
                : (_hover ? T.surfaceHover : T.bg.withValues(alpha: 0.55)),
            borderRadius: BorderRadius.circular(T.radiusSm),
            border: Border.all(
              color: on ? T.accent.withValues(alpha: 0.35) : T.inkLine,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: on ? T.accent.withValues(alpha: 0.12) : T.inkSoft,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: BrushIcon(widget.icon,
                    size: 14, color: on ? T.accent : T.textDim),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(12,
                            weight: on ? FontWeight.w600 : FontWeight.w500,
                            color: on ? T.text : T.text)),
                    if (widget.subtitle.isNotEmpty)
                      Text(widget.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9, color: T.textFaint)),
                  ],
                ),
              ),
              if (widget.trailing.isNotEmpty)
                Text(widget.trailing, style: ui(9.5, color: T.textFaint)),
              const SizedBox(width: 2),
              BrushIcon(Icons.chevron_right,
                  size: 13, color: on ? T.accent : T.textFaint),
            ],
          ),
        ),
      ),
    );
  }
}

class MetaChip extends StatelessWidget {
  const MetaChip(this.text, {super.key, this.color = T.textFaint, this.bold = false});

  final String text;
  final Color color;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(text,
          style: ui(9.5,
              color: color, weight: bold ? FontWeight.w600 : FontWeight.w400)),
    );
  }
}

class FieldLabel extends StatelessWidget {
  const FieldLabel(this.text, {super.key, this.hint = ''});

  final String text;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5, top: 2),
      child: Row(
        children: [
          Text(text, style: ui(11, color: T.textDim, weight: FontWeight.w600)),
          if (hint.isNotEmpty) ...[
            const SizedBox(width: 6),
            Expanded(
              child: Text(hint,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(9.5, color: T.textFaint)),
            ),
          ],
        ],
      ),
    );
  }
}

/// 空态：一句话说清楚「为什么这里是空的」以及下一步做什么。
class EmptyHint extends StatelessWidget {
  const EmptyHint({
    super.key,
    required this.icon,
    required this.title,
    this.desc = '',
    this.action,
  });

  final IconData icon;
  final String title;
  final String desc;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BrushIcon(icon, size: 26, color: T.textFaint),
            const SizedBox(height: 12),
            Text(title, style: ui(12.5, color: T.textDim)),
            if (desc.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(desc,
                  textAlign: TextAlign.center,
                  style: ui(10.5, color: T.textFaint, height: 1.7)),
            ],
            if (action != null) ...[const SizedBox(height: 14), action!],
          ],
        ),
      ),
    );
  }
}
