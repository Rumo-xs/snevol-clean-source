/// 生图条的**外观**：一条贴在屏幕底部的胶囊 + 自绘的选区高亮。
///
/// 形态演进：v1 贴选区的小浮窗（挡字、右侧被裁）→ v2 底部横条但每个控件各自
/// 带边框，看着像几个零件拼在一起 → v3 就是现在这个**单一胶囊**：
/// 整条只有一个容器，内部靠留白与一条极细竖线分区，没有第二个边框。
///
/// 与 [SelectionGenBar] 分开：那边是"什么时候出现、生完插哪里"的状态机，
/// 这里是纯展示，不碰编辑器。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/ink_icons.dart';
import '../core/theme.dart';

class GenBarPanel extends StatelessWidget {
  const GenBarPanel({
    super.key,
    required this.models,
    required this.pick,
    required this.loading,
    required this.busy,
    required this.error,
    required this.selChars,
    required this.hint,
    required this.hintFocus,
    required this.onPick,
    required this.onGo,
    required this.onClose,
    required this.onTextOp,
  });

  final List<Map<String, dynamic>> models;
  final int pick;
  final bool loading;
  final bool busy;
  final String error;
  final int selChars;
  final TextEditingController hint;
  final FocusNode hintFocus;
  final void Function(int) onPick;
  final VoidCallback onGo;
  final VoidCallback onClose;

  /// 选区的文字操作：copy / cut / paste / bold / italic / delete / find。
  final void Function(String op) onTextOp;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    height: 42,
                    padding: const EdgeInsets.only(left: 12, right: 6),
                    decoration: BoxDecoration(
                      color: T.surface,
                      borderRadius: BorderRadius.circular(21),
                      border: Border.all(color: T.inkLine),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x22000000),
                          blurRadius: 18,
                          offset: Offset(0, 6),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        _textOps(),
                        Container(
                          width: 1,
                          height: 16,
                          margin: const EdgeInsets.symmetric(horizontal: 7),
                          color: T.inkLineFaint,
                        ),
                        const BrushIcon(
                          Icons.auto_awesome_outlined,
                          size: 13,
                          color: T.accent,
                        ),
                        const SizedBox(width: 7),
                        _picker(),
                        Container(
                          width: 1,
                          height: 16,
                          margin: const EdgeInsets.symmetric(horizontal: 9),
                          color: T.inkLineFaint,
                        ),
                        Expanded(child: _field()),
                        const SizedBox(width: 8),
                        _go(),
                        const SizedBox(width: 2),
                        IconButton(
                          // 生成中也能关：请求后台跑完自己插标记，
                          // 禁用它等于把人锁在这条 60 秒的横条前面。
                          onPressed: onClose,
                          icon: const BrushIcon(
                            Icons.close,
                            size: 13,
                            color: T.textFaint,
                          ),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 24,
                            minHeight: 24,
                          ),
                          tooltip: '关闭',
                        ),
                      ],
                    ),
                  ),
                  if (error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 5, 14, 0),
                      child: Text(
                        error,
                        style: ui(10, color: T.red, height: 1.6),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 选区的文字操作。放最左边、无底色，整条仍然只有一个容器 ——
  /// 加一排带边框的小方块会把这条胶囊重新拆成"零件"。
  Widget _textOps() {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _iconBtn(Icons.format_bold, '加粗（写 **标记**）', 'bold'),
        _iconBtn(Icons.format_italic, '斜体（写 _标记_）', 'italic'),
        _iconBtn(Icons.content_copy, '复制', 'copy'),
        PopupMenuButton<String>(
          tooltip: '更多文字操作',
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 26),
          icon: const BrushIcon(Icons.more_horiz, size: 14, color: T.textFaint),
          onSelected: onTextOp,
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'cut', child: Text('剪切')),
            PopupMenuItem(value: 'paste', child: Text('粘贴')),
            PopupMenuItem(value: 'delete', child: Text('删除选中')),
            PopupMenuDivider(),
            PopupMenuItem(value: 'find', child: Text('查找替换…')),
          ],
        ),
      ],
    );
  }

  Widget _iconBtn(IconData icon, String tip, String op) {
    return Tooltip(
      message: tip,
      waitDuration: const Duration(milliseconds: 400),
      child: InkWell(
        onTap: busy ? null : () => onTextOp(op),
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: BrushIcon(icon, size: 14, color: T.textDim),
        ),
      ),
    );
  }

  Widget _picker() {
    if (loading) {
      return const SizedBox(
        width: 12,
        height: 12,
        child: CircularProgressIndicator(strokeWidth: 1.6, color: T.textFaint),
      );
    }
    if (models.isEmpty) return Text('无生图模型', style: ui(10, color: T.textFaint));
    return DropdownButtonHideUnderline(
      child: DropdownButton<int>(
        value: pick.clamp(0, models.length - 1),
        isDense: true,
        dropdownColor: T.surfaceAlt,
        borderRadius: BorderRadius.circular(10),
        style: ui(11, color: T.textDim),
        icon: const Padding(
          padding: EdgeInsets.only(left: 3),
          child: BrushIcon(Icons.expand_more, size: 12, color: T.textFaint),
        ),
        items: [
          for (var i = 0; i < models.length; i++)
            DropdownMenuItem(
              value: i,
              child: Text(
                '${models[i]['label'] ?? models[i]['id']}',
                style: ui(11),
              ),
            ),
        ],
        onChanged: busy ? null : (v) => onPick(v ?? 0),
      ),
    );
  }

  Widget _field() {
    final text = selChars > 0 ? '已选 $selChars 字' : '未选正文';
    return TextField(
      controller: hint,
      focusNode: hintFocus,
      enabled: !busy,
      style: ui(11.5),
      cursorHeight: 14,
      cursorColor: T.accent,
      decoration: InputDecoration(
        isDense: true,
        border: InputBorder.none,
        isCollapsed: true,
        hintText: '$text · 要画成什么样（可留空，按原文画）',
        hintStyle: ui(11, color: T.textFaint),
      ),
      onSubmitted: (_) {
        if (!busy) onGo();
      },
    );
  }

  Widget _go() {
    if (busy) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 11,
            height: 11,
            child: CircularProgressIndicator(strokeWidth: 1.6, color: T.accent),
          ),
          const SizedBox(width: 6),
          Text('生成中…', style: ui(10.5, color: T.textDim)),
        ],
      );
    }
    return GestureDetector(
      onTap: onGo,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: T.accent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Text('生图', style: ui(11.5, color: const Color(0xFFFFFBF3))),
      ),
    );
  }
}

/// 自绘选区高亮。
///
/// 底部条的输入框一旦拿到焦点，`EditableText` 就不再画选区了 ——
/// 用户会以为"刚选的那句没了"。这一层替它画。
///
/// 用 `repaint:` 绑 [ValueListenable] 而不是每次 `setState`：选区在鼠标拖动期间
/// 每帧都变，走 setState 会重建浮层并把拖拽手势打断。绑 notifier 只重绘。
class GenSelPainter extends CustomPainter {
  GenSelPainter(this.rects) : super(repaint: rects);

  final ValueListenable<List<Rect>> rects;

  @override
  void paint(Canvas canvas, Size size) {
    final rs = rects.value;
    if (rs.isEmpty) return;
    final p = Paint()..color = T.accent.withValues(alpha: 0.16);
    for (final r in rs) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(r.inflate(1), const Radius.circular(2)),
        p,
      );
    }
  }

  @override
  bool shouldRepaint(covariant GenSelPainter old) => false;
}
