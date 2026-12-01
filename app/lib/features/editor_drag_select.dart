/// 正文的鼠标拖选兜底。
///
/// 为什么需要自己实现：`EditableText` 自带的拖选走 Flutter 的手势竞技场
/// （`PanGestureRecognizer` 与滚动容器等竞争），在桌面端有相当比例的
/// "按下能落光标、拖动却不出选区"的情况 —— 用户这台机器就是这样，
/// 键盘能选、鼠标拖不出来。
///
/// 这里不去修竞技场（那是框架内部），而是用 `Listener` **观察**指针，
/// 一旦发现"鼠标已经拖出 4px，但 controller.selection 还停在 down 时的
/// 塌缩光标"，就自己用 `RenderEditable.getPositionForPoint` 算偏移并接管。
///
/// 三条安全线：
/// 1. 系统手势只要先形成选区（`selection` 非塌缩），立刻让路，不双写；
/// 2. 只认鼠标主键，触屏/触控板行为完全不动；
/// 3. `Listener` 只观察不消耗事件，`EditableText` 自己的点击落光标不受影响。
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

class DragSelectLayer extends StatefulWidget {
  const DragSelectLayer({
    super.key,
    required this.controller,
    required this.editorKey,
    required this.child,
  });

  final TextEditingController controller;
  final GlobalKey<EditableTextState> editorKey;
  final Widget child;

  @override
  State<DragSelectLayer> createState() => _DragSelectLayerState();
}

class _DragSelectLayerState extends State<DragSelectLayer> {
  int? _anchor;
  Offset? _downAt;

  /// 已经由本层接管（避免和系统手势互相抖）。
  bool _mine = false;

  /// 系统自己选出来了 —— 立即让路。
  bool _systemWon = false;

  void _down(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.mouse) return;
    if (e.buttons & kPrimaryButton == 0) return;
    _anchor = _offsetAt(e.position);
    _downAt = e.position;
    _mine = false;
    _systemWon = false;
  }

  void _move(PointerMoveEvent e) {
    final from = _anchor;
    if (from == null || _systemWon) return;

    final sel = widget.controller.selection;
    if (!_mine) {
      // 系统已经拉出选区了：它是主力，我们退场
      if (sel.isValid && !sel.isCollapsed) {
        _systemWon = true;
        return;
      }
      if ((e.position - (_downAt ?? e.position)).distance < 4) return;
      _mine = true;
    }

    final to = _offsetAt(e.position);
    if (to == null) return;
    // 允许反向拖：base 是起点，extent 是当前点，和系统行为一致
    widget.controller.selection = TextSelection(
      baseOffset: from,
      extentOffset: to,
    );
  }

  /// 抬手时**再写一次**选区。
  ///
  /// 必须这么做：这次按下在 `EditableText` 眼里仍然是一次 tap，它会先在自己的
  /// `onSingleTapUp` 里把 selection 重置成塌缩光标 —— 我们按住拖出来的选区
  /// 就这样被抹掉（实测 selection 会变回 `collapsed(offset:0)`）。
  /// 事件分发是先子后父，所以父层的 Listener 在 up 时最后执行，能把它盖回去。
  void _up(PointerUpEvent e) {
    if (_mine && _anchor != null) {
      final to = _offsetAt(e.position);
      if (to != null) {
        widget.controller.selection = TextSelection(
          baseOffset: _anchor!,
          extentOffset: to,
        );
      }
    }
    _reset(e);
  }

  void _reset(PointerEvent _) {
    _anchor = null;
    _downAt = null;
    _mine = false;
    _systemWon = false;
  }

  int? _offsetAt(Offset global) {
    final re = widget.editorKey.currentState?.renderEditable;
    if (re == null || !re.hasSize) return null;
    // 注意：`getPositionForPoint` 收的是**全局坐标**，它内部自己做 globalToLocal。
    // 先前我在这里又转了一次，坐标成了负数、被钳到 0 —— 拖一整段都只得到 offset 0。
    final pos = re.getPositionForPoint(global);
    final max = widget.controller.text.length;
    return math.min(math.max(pos.offset, 0), max);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _reset,
      // Listener 不消耗事件，EditableText 仍能收到点击/输入
      child: widget.child,
    );
  }
}
