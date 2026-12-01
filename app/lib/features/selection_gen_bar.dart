/// 选中正文 → 底部弹出生图条 → 出图后把标记插回段落下方。
///
/// 三条硬约束：正文控件不能拆（选区/撤销/输入法都绑在那一个 EditableText 上）；
/// 浮层不能压字（v1 的贴选区浮窗上线即被否）；拖动期间不能 rebuild
/// （选区每帧在变，一 rebuild 就把拖拽手势打断）。
/// 条放 [Overlay] 而不是这个 Stack：后者的 `bottom` 指"全文末尾"而非"屏幕底部"。
library;

import '../core/agent_debug.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import 'find_replace_dialog.dart';
import 'selection_gen_panel.dart';
import 'selection_gen_util.dart';

class SelectionGenBar extends StatefulWidget {
  const SelectionGenBar({super.key, required this.state});

  final AppState state;

  @override
  State<SelectionGenBar> createState() => _SelectionGenBarState();
}

class _SelectionGenBarState extends State<SelectionGenBar> {
  final TextEditingController _hint = TextEditingController();
  final FocusNode _hintFocus = FocusNode();

  TextSelection? _sel;

  /// 选区矩形走 notifier：拖动期间每帧都在变，走 setState 会重建浮层、
  /// 把手势打断（实测表现就是"鼠标拖拽选不中"）。
  final ValueNotifier<List<Rect>> _rects = ValueNotifier(const []);

  /// 拖动结束才干活。120ms 足够让"一下拖到底"的中间态全部被吞掉。
  Timer? _settle;

  int _selChars = 0;

  OverlayEntry? _entry;
  bool _syncQueued = false;

  List<Map<String, dynamic>> _models = const [];
  int _pick = 0;

  /// 用户选的模型按 **id** 记，不按下标。列表重载/顺序变化/浮层重建都不会
  /// 把它悄悄变回第 0 个（第 0 个正好是 5.0 Pro）—— 这就是"选了 flash 出了 pro"的根因。
  String _pickedId = '';
  String _pickedProvider = '';
  bool _loadingModels = false;
  bool _busy = false;
  String _err = '';

  /// 我们自己改正文时不要再触发一次选区解析。
  bool _suppress = false;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    s.editor.addListener(_onEditor);
    _hintFocus.addListener(_onHintFocus);
  }

  @override
  void dispose() {
    s.editor.removeListener(_onEditor);
    _hintFocus.removeListener(_onHintFocus);
    _settle?.cancel();
    _dropEntry();
    _rects.dispose();
    _hint.dispose();
    _hintFocus.dispose();
    super.dispose();
  }

  void _onHintFocus() {
    if (!_hintFocus.hasFocus && mounted) {
      final sel = s.editor.selection;
      if (!sel.isValid || sel.isCollapsed) _close();
    }
  }

  void _onEditor() {
    if (_suppress || _busy) return;
    final sel = s.editor.selection;
    final text = s.editor.text;
    if (!sel.isValid || sel.isCollapsed || sel.end > text.length) {
      // 取消选区要立刻收条；这里没有 rebuild，只有 notifier 与 Overlay 操作。
      _settle?.cancel();
      if (!_hintFocus.hasFocus) _close();
      return;
    }
    final picked = text.substring(sel.start, sel.end);
    if (picked.trim().isEmpty) return;

    // 拖动中什么都不做：等手停下来再算矩形、再弹条。
    _settle?.cancel();
    _settle = Timer(const Duration(milliseconds: 120), () {
      if (!mounted || _busy) return;
      final cur = s.editor.selection;
      final body = s.editor.text;
      if (!cur.isValid || cur.isCollapsed || cur.end > body.length) return;
      final hit = body.substring(cur.start, cur.end);
      if (hit.trim().isEmpty) return;
      _sel = cur;
      _selChars = hit.trim().length;
      _recompute();
      if (_models.isEmpty && !_loadingModels) _loadModels();
      _scheduleSync();
    });
  }

  /// 选区矩形（换算到本组件所在 Stack 的局部坐标）。
  ///
  /// 只更新 notifier —— 不 setState。这是整个浮条里唯一每帧都可能跑的路径，
  /// 它一旦 rebuild，正文的拖拽选中就会被打断。
  void _recompute() {
    final sel = _sel;
    final re = s.editorKey.currentState?.renderEditable;
    final box = context.findRenderObject() as RenderBox?;
    if (sel == null ||
        re == null ||
        box == null ||
        !box.hasSize ||
        !re.hasSize) {
      return;
    }
    final boxes = re.getBoxesForSelection(sel);
    if (boxes.isEmpty) return;
    final rects = <Rect>[];
    for (final b in boxes) {
      final tl = re.localToGlobal(Offset(b.left, b.top), ancestor: box);
      rects.add(tl & Size(math.max(b.right - b.left, 1), b.bottom - b.top));
    }
    _rects.value = rects;
    // 条上的"已选 N 字"要跟着变；Overlay 在正文树之外，重建它不影响手势。
    _entry?.markNeedsBuild();
  }

  /// `setState` 只重画高亮层；底部条不在本 widget 树里，要单独通知重建。
  void _refresh() {
    if (!mounted) return;
    setState(() {});
    _entry?.markNeedsBuild();
  }

  /// 插入/移除 Overlay 只能在帧后做 —— build 期间动 Overlay 会抛。
  void _scheduleSync() {
    if (_syncQueued) return;
    _syncQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncQueued = false;
      _syncOverlay();
    });
  }

  void _syncOverlay() {
    if (!mounted) return;
    final want = _sel != null;
    if (want && _entry == null) {
      final overlay = Overlay.maybeOf(context);
      if (overlay == null) return;
      _entry = OverlayEntry(
        builder: (_) => Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: GenBarPanel(
            models: _models,
            pick: _pick,
            loading: _loadingModels,
            busy: _busy,
            error: _err,
            selChars: _selChars,
            hint: _hint,
            hintFocus: _hintFocus,
            onPick: (i) {
              _pick = i;
              _pickedId = '${_models[i]['id'] ?? ''}';
              _pickedProvider = '${_models[i]['provider'] ?? ''}';
              _refresh();
            },
            onGo: _generate,
            onClose: _close,
            onTextOp: _textOp,
          ),
        ),
      );
      overlay.insert(_entry!);
    } else if (!want) {
      _dropEntry();
    } else {
      _entry?.markNeedsBuild();
    }
  }

  void _dropEntry() {
    try {
      _entry?.remove();
    } catch (e) {
      agentTrace('warn', '_dropEntry 失败：$e');
      // 已经随 Overlay 一起销毁了
    }
    _entry = null;
  }

  /// 选区的文字操作（复制/剪切/粘贴/加粗/斜体/删除/查找）。
  /// 逻辑在 util 里，这里只负责弹提示与打开查找框。
  Future<void> _textOp(String op) async {
    if (!mounted) return;
    final msg = await runTextOp(
      s.editor,
      op,
      onFind: () => showFindReplace(context, s),
    );
    if (msg != null && mounted) showGenToast(context, msg);
    s.markDirty();
  }

  Future<void> _loadModels() async {
    _loadingModels = true;
    _refresh();
    try {
      final list = await s.client.imageModels();
      if (!mounted) return;
      _models = list;
      // 保留用户已选的模型；列表顺序变了也能找回来
      if (_pickedId.isNotEmpty) {
        final hit = list.indexWhere((m) => '${m['id']}' == _pickedId);
        _pick = hit >= 0 ? hit : 0;
      } else {
        _pick = 0;
        if (list.isNotEmpty) {
          _pickedId = '${list.first['id'] ?? ''}';
          _pickedProvider = '${list.first['provider'] ?? ''}';
        }
      }
      _err = list.isEmpty ? '还没有配生图模型：设置 › 模型厂商 › 火山方舟 › 配置密钥' : '';
    } catch (e) {
      _err = '拉取生图模型失败：$e';
    } finally {
      _loadingModels = false;
      _refresh();
    }
  }

  void _close() {
    if (!mounted) return;
    _settle?.cancel();
    _sel = null;
    _rects.value = const [];
    _err = '';
    _scheduleSync();
  }

  Future<void> _generate() async {
    // 明确用用户选的 id；为空就报错，绝不静默让引擎挑默认的 5.0 Pro
    if (_pickedId.isEmpty || _pickedProvider.isEmpty) {
      _err = '没有可用的生图模型：设置 › 模型厂商 › 火山方舟 配好密钥后再试';
      _refresh();
      return;
    }
    final sel = _sel;
    if (sel == null) return;

    _busy = true;
    _err = '';
    _refresh();
    final (mark, err) = await generateIllustrationFor(
      s,
      sel,
      provider: _pickedProvider,
      model: _pickedId,
      hint: _hint.text.trim(),
    );
    if (!mounted) return;
    _busy = false;
    if (err != null) {
      _err = err;
      _refresh();
      return;
    }
    _sel = null;
    _rects.value = const [];
    _hint.clear();
    _refresh();
    _scheduleSync();
    showGenToast(context, '插图已插入 · $_pickedId · $mark');
  }

  @override
  Widget build(BuildContext context) {
    // 只有高亮层在这里；底部条在 Overlay 里（见类注释第 3 条）。
    return IgnorePointer(child: CustomPaint(painter: GenSelPainter(_rects)));
  }
}
