import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 轻量折叠块。面板空间有限，信息默认收起，点开才占版面。
class Collapsible extends StatefulWidget {
  const Collapsible({
    super.key,
    required this.title,
    required this.child,
    this.trailing = '',
    this.icon,
    this.initiallyOpen = false,
    this.maxHeight = 220,
  });

  final String title;
  final String trailing;
  final IconData? icon;
  final Widget child;
  final bool initiallyOpen;
  final double maxHeight;

  @override
  State<Collapsible> createState() => _CollapsibleState();
}

class _CollapsibleState extends State<Collapsible> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: () => setState(() => _open = !_open),
          child: Container(
            height: 28,
            padding: const EdgeInsets.only(left: 14, right: 10),
            decoration: const BoxDecoration(
              border: Border(top: BorderSide(color: T.border)),
            ),
            child: Row(
              children: [
                BrushIcon(
                  _open ? Icons.expand_more : Icons.chevron_right,
                  size: 14,
                  color: T.textFaint,
                ),
                const SizedBox(width: 3),
                if (widget.icon != null) ...[
                  BrushIcon(widget.icon, size: 12, color: T.textFaint),
                  const SizedBox(width: 5),
                ],
                Flexible(
                  child: Text(widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(10.5, color: T.textDim)),
                ),
                const Spacer(),
                if (widget.trailing.isNotEmpty)
                  Flexible(
                    child: Text(widget.trailing,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: ui(10, color: T.textFaint)),
                  ),
              ],
            ),
          ),
        ),
        if (_open)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: widget.maxHeight),
            child: widget.child,
          ),
      ],
    );
  }
}
