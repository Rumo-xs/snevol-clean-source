import 'package:flutter/material.dart';

import '../core/ink_icons.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'model_inline_editor.dart';
import 'provider_panel_header.dart';

/// 右侧「这家厂商的模型表」。
///
/// 整合后只保留一条主线：左边选厂商 → 右边看它的模型。
/// 以前是「长列表里展开卡片、点编辑再开 478 行厂商编辑器改一个上下文」，
/// 改一个字段要穿三层；现在上下文与能力就在行内改，改完直接回写这一家。
class ProviderModelsPanel extends StatefulWidget {
  const ProviderModelsPanel({
    super.key,
    required this.provider,
    required this.query,
    required this.capsMeta,
    required this.probes,
    required this.busy,
    required this.onProbe,
    required this.onEditProvider,
    required this.onPull,
    required this.onDuplicate,
    required this.onDelete,
    required this.onSaveKey,
    required this.onSaveModel,
  });

  final ProviderInfo provider;

  /// 顶部搜索框的关键字：为空不过滤，否则按 模型 id / 名称 匹配。
  final String query;
  final List<Map<String, dynamic>> capsMeta;
  final Map<String, String> probes;
  final Map<String, bool> busy;
  final void Function(String pid, String mid) onProbe;
  final VoidCallback onEditProvider;
  final VoidCallback onPull;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;
  final Future<bool> Function(String pid, String key) onSaveKey;
  final Future<bool> Function(String modelId, int ctxIn, int ctxOut, List<String> caps)
      onSaveModel;

  @override
  State<ProviderModelsPanel> createState() => _ProviderModelsPanelState();
}

class _ProviderModelsPanelState extends State<ProviderModelsPanel> {
  String? _editId;

  /// 分类筛选：''=全部，其余为 text / audio / image。
  ///
  /// 火山方舟这类厂商把文本、语音、生图塞在同一家下面，一条平铺列表里
  /// 「doubao-seedream-5-0-pro」和「doubao-seed-2.1-pro」长得太像 ——
  /// 分组 + 筛选是按用途找模型，比按名字找快。
  String _kind = '';

  /// 侧载生成的厂商：模型表由宿主同步，行内改会被下次启动覆盖。
  bool get _readOnly => widget.provider.id == 'jethub';

  static const List<String> _kindOrder = ['text', 'image', 'video', 'audio', 'embedding', '3d'];

  @override
  void didUpdateWidget(covariant ProviderModelsPanel old) {
    super.didUpdateWidget(old);
    if (old.provider.id != widget.provider.id) {
      _editId = null;
      _kind = '';
    }
  }

  List<ModelInfo> get _models {
    final q = widget.query.trim().toLowerCase();
    final all = widget.provider.models;
    if (q.isEmpty) return all;
    return all
        .where((m) =>
            m.id.toLowerCase().contains(q) || m.label.toLowerCase().contains(q))
        .toList();
  }

  /// 过滤 + 按 文本 → 语音 → 图片 分桶（桶内保持声明顺序）。
  ///
  /// 不用 `sort`：Dart 的 sort 不保证稳定，界面顺序会随实现变化。
  List<ModelInfo> get _visible {
    final hit = _models.where((m) => _kind.isEmpty || m.kind == _kind);
    if (_kind.isNotEmpty) return hit.toList();
    final out = <ModelInfo>[];
    for (final k in _kindOrder) {
      out.addAll(hit.where((m) => m.kind == k));
    }
    return out;
  }

  bool get _mixed => widget.provider.models.any((m) => m.kind != 'text');

  /// 带组头的扁平行序列：组头是 String（kind），行是 ModelInfo。
  List<Object> get _rows {
    final out = <Object>[];
    String? last;
    for (final m in _visible) {
      if (m.kind != last) {
        out.add(m.kind);
        last = m.kind;
      }
      out.add(m);
    }
    return out;
  }

  int _countOf(String kind) =>
      widget.provider.models.where((m) => kind.isEmpty || m.kind == kind).length;

  /// kind → 中文。分组头和筛选条共用一份，避免两处各写一套 switch 后跑偏。
  static String _kindText(String kind) => switch (kind) {
        'image' => '图片',
        'video' => '视频',
        'audio' => '语音',
        'embedding' => '向量',
        '3d' => '3D',
        _ => '文本',
      };

  @override
  Widget build(BuildContext context) {
    final p = widget.provider;
    return Container(
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(T.panelRadius),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ProviderPanelHeader(
            provider: p,
            readOnly: _readOnly,
            onEdit: widget.onEditProvider,
            onPull: widget.onPull,
            onDuplicate: widget.onDuplicate,
            onDelete: widget.onDelete,
            onSaveKey: widget.onSaveKey,
          ),
          const Divider(height: 1, color: T.inkLineFaint),
          // 列宽按可用宽度算：原来是固定 526，窗口一窄右侧就撑爆
          // （截图里那条黄黑警示带就是它）。这里让「模型」列吸收剩余宽度，
          // 窄到放不下时依次收起 价格 → 状态 → 上下文，而不是溢出。
          Expanded(
            child: LayoutBuilder(
              builder: (context, cons) {
                final cols = _Cols(cons.maxWidth);
                if (_models.isEmpty) return _empty();
                final rows = _rows;
                return Column(
                  children: [
                    if (_mixed) _kindBar(),
                    _tableHead(cols),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.only(bottom: 12),
                        itemCount: rows.length,
                        itemBuilder: (_, i) {
                          final row = rows[i];
                          if (row is String) return _groupHead(row);
                          return _row(p, row as ModelInfo, cols);
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 分类筛选条。只有混装厂商才出现 —— 纯文本厂商加一排 chip 是纯噪音。
  Widget _kindBar() {
    final items = <(String, String, int)>[
      ('', '全部', _countOf('')),
      for (final k in _kindOrder)
        if (_countOf(k) > 0) (k, _kindText(k), _countOf(k)),
    ];
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 8, 14, 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final e in items) _chip(e.$1, e.$2, e.$3),
        ],
      ),
    );
  }

  Widget _chip(String kind, String label, int n) {
    final on = _kind == kind;
    return GestureDetector(
      onTap: () => setState(() => _kind = kind),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: on ? T.bg : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: on ? T.inkLine : T.inkLineFaint),
        ),
        child: Text('$label $n',
            style: ui(10.5, color: on ? T.text : T.textFaint)),
      ),
    );
  }

  Widget _groupHead(String kind) {
    final n = widget.provider.models.where((m) => m.kind == kind).length;
    final label = _kindText(kind);
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 10, 14, 3),
      child: Row(
        children: [
          Text(label, style: ui(10.5, weight: FontWeight.w600, color: T.textDim)),
          const SizedBox(width: 6),
          Text('$n', style: ui(9.5, color: T.textFaint)),
        ],
      ),
    );
  }

  Widget _tableHead(_Cols c) {
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 7, 14, 7),
      color: const Color(0x0A2A2723),
      child: Row(
        children: [
          Expanded(child: _head('模型')),
          if (c.showCtx) SizedBox(width: c.ctxW, child: _head('上下文')),
          if (c.showPrice) SizedBox(width: c.priceW, child: _head('价格/1M')),
          if (c.showCaps) SizedBox(width: c.capsW, child: _head('能力')),
          if (c.showStatus) SizedBox(width: c.statusW, child: _head('状态')),
          SizedBox(width: c.opW, child: _head('操作')),
        ],
      ),
    );
  }

  Widget _head(String t) => Text(t, style: ui(10, color: T.textFaint));

  Widget _row(ProviderInfo p, ModelInfo m, _Cols c) {
    final key = '${p.id}/${m.id}';
    final result = widget.probes[key];
    final ok = result?.startsWith('通') ?? false;
    final editing = _editId == m.id;

    return Column(
      children: [
        InkWell(
          onTap: _readOnly ? null : () => setState(() => _editId = editing ? null : m.id),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 7, 14, 7),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(m.label, style: ui(12.5), overflow: TextOverflow.ellipsis),
                      Text(m.id,
                          style: ui(9.5, color: T.textFaint),
                          overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                if (c.showCtx)
                  SizedBox(
                      width: c.ctxW,
                      child: Text(m.ctxLabel, style: ui(11, color: T.textDim))),
                if (c.showPrice)
                  SizedBox(
                      width: c.priceW,
                      child: Text(m.priceLabel, style: ui(10, color: T.textFaint))),
                if (c.showCaps)
                  SizedBox(
                    width: c.capsW,
                    child: Wrap(
                      spacing: 4,
                      runSpacing: 2,
                      children: [
                        for (final cap in m.caps.take(c.maxCaps))
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: T.bg,
                              borderRadius: BorderRadius.circular(3),
                            ),
                            child: Text(cap, style: ui(9, color: T.textFaint)),
                          ),
                      ],
                    ),
                  ),
                if (c.showStatus)
                  SizedBox(
                    width: c.statusW,
                    // 状态列只有几十像素，失败原因（HTTP/TLS/上游）必然被省略号吃掉。
                    // 鼠标停上去看全文，省得为了看一句话去翻日志。
                    child: Tooltip(
                      message: result ?? '待探测',
                      waitDuration: const Duration(milliseconds: 400),
                      child: Text(
                        result ?? '待探测',
                        overflow: TextOverflow.ellipsis,
                        style: ui(9.5,
                            color: result == null
                                ? T.textFaint
                                : (ok ? T.green : T.red)),
                      ),
                    ),
                  ),
                SizedBox(
                  width: c.opW,
                  child: TextButton(
                    onPressed:
                        widget.busy[key] == true ? null : () => widget.onProbe(p.id, m.id),
                    child: Text('探测', style: ui(10.5, color: T.textDim)),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (editing)
          ModelInlineEditor(
            key: ValueKey('${p.id}/${m.id}'),
            model: m,
            capsMeta: widget.capsMeta,
            onSave: (ctxIn, ctxOut, caps) =>
                widget.onSaveModel(m.id, ctxIn, ctxOut, caps),
            onCancel: () => setState(() => _editId = null),
          ),
        const Divider(height: 1, color: Color(0x112A2723)),
      ],
    );
  }

  Widget _empty() {
    final hasQuery = widget.query.trim().isNotEmpty;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BrushIcon(hasQuery ? Icons.search_off : Icons.inbox_outlined,
              size: 26, color: T.textFaint),
          const SizedBox(height: 10),
          Text(hasQuery ? '没有匹配的模型' : '这家还没有模型',
              style: ui(12, color: T.textDim)),
        ],
      ),
    );
  }
}


/// 一张表的列宽策略。宽度不够时**先收内容、再收列**，绝不让 Row 溢出。
///
/// 顺序是有讲究的：价格 > 状态 > 能力 > 上下文 的取舍优先级。
/// 模型名和操作按钮永远在 —— 那两列没了这张表就没用了。
class _Cols {
  _Cols(double maxWidth) {
    final w = maxWidth - 32; // 18 + 14 内边距
    opW = 58;
    showCtx = w >= 430;
    showPrice = w >= 520;
    showCaps = w >= 620;
    showStatus = w >= 700;
    ctxW = showPrice ? 76 : 64;
    priceW = showPrice ? 84 : 0;
    statusW = showStatus ? 68 : 0;
    capsW = showCaps ? (showStatus ? 130 : 110) : 0;
    maxCaps = showStatus ? 4 : 2;
  }

  double opW = 58;
  double ctxW = 76;
  double priceW = 0;
  double statusW = 0;
  double capsW = 0;
  int maxCaps = 2;
  bool showCtx = false;
  bool showPrice = false;
  bool showCaps = false;
  bool showStatus = false;
}
