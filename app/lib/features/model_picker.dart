import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 模型选择：按厂商分组的下拉面板 + 当前模型的档位设置。
///
/// 之前是一个平铺的 DropdownButton，接了网关之后模型有十几个，
/// 一拉下来铺满整屏、还看不出哪个属于哪家。现在：
///   · 点模型 → 按厂商分组、固定高度、内部滚动；
///   · 再点当前选中的那一个 → 打开该模型的「上下文档位 / 推理强度」；
///   · 面板右上角的齿轮同样直达设置。
class ModelPickerButton extends StatelessWidget {
  const ModelPickerButton({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final ref = state.activeModel;
    final model = _modelOf(state, ref);
    final pref = state.prefOf(ref);
    final label = model?.label ?? '选模型';
    return Tooltip(
      message: '选择模型 · 再次点击当前模型可改档位',
      child: InkWell(
        onTap: () => _open(context, state),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: T.inkLine),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(10.5, color: ref == null ? T.textFaint : T.textDim),
                ),
              ),
              // 显示「有效窗口」= min(档位, 模型上限)，和圆饼分母同源
              const SizedBox(width: 4),
              Text(_fmtTokens(_effectiveWindow(state, ref)),
                  style: ui(8.5, color: T.accent, weight: FontWeight.w600)),
              if (pref.effort.isNotEmpty) ...[
                const SizedBox(width: 4),
                Text(pref.effortLabel,
                    style: ui(8.5, color: T.textFaint, weight: FontWeight.w600)),
              ],
              const SizedBox(width: 2),
              const BrushIcon(Icons.expand_more, size: 13, color: T.textFaint),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context, AppState state) async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;

    final rect = Rect.fromPoints(
      box.localToGlobal(Offset.zero, ancestor: overlay),
      box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
    );

    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(rect, Offset.zero & overlay.size),
      color: T.surfaceAlt,
      elevation: 14,
      constraints: const BoxConstraints(minWidth: 296, maxWidth: 320),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: T.borderStrong),
      ),
      items: [
        PopupMenuItem<String>(
          enabled: false,
          padding: EdgeInsets.zero,
          child: ModelMenu(
            state: state,
            selected: state.activeModel,
            onPick: (ref, isSelected) =>
                Navigator.pop(context, isSelected ? 'settings:$ref' : ref),
            onSettings: () =>
                Navigator.pop(context, 'settings:${state.activeModel}'),
          ),
        ),
      ],
    );

    if (picked == null || !context.mounted) return;
    if (picked.startsWith('settings:')) {
      await showModelSettings(context, state, picked.substring(9));
    } else if (picked.isNotEmpty) {
      state.selectModel(picked);
    }
  }
}

ModelInfo? _modelOf(AppState state, String? ref) {
  if (ref == null) return null;
  for (final p in state.providers) {
    for (final m in p.models) {
      if ('${p.id}/${m.id}' == ref) return m;
    }
  }
  return null;
}

/// 有效窗口：设了档位就取 min(档位, 模型上限)，没设就用模型上限。
int _effectiveWindow(AppState state, String? ref) {
  final m = _modelOf(state, ref);
  final cap = m?.ctxIn ?? 0;
  if (ref == null) return cap;
  if (!state.modelPrefs.containsKey(ref)) return cap;
  final tier = state.prefOf(ref).ctx == '1m' ? 1000000 : 300000;
  return cap > 0 ? (tier < cap ? tier : cap) : tier;
}

String _fmtTokens(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(0)}k';
  return '$n';
}

/// 一个可折叠的「来源」分组。
///
/// 来源 = 厂商 + 渠道，不是只看厂商：jethub 一家就带 138 个模型，
/// 里面其实是 buddy / trae / aggregate / qodercn / opencode 五条通路。
/// 只按厂商分组等于没分，138 行照样要滚到底。
class _Group {
  _Group(this.key, this.label, this.models);

  final String key;
  final String label;

  /// (完整引用 `provider/modelId`, 模型)
  final List<(String, ModelInfo)> models;
}

String _channelName(String ch) {
  const zh = {
    'buddy': 'Buddy',
    'trae': 'Trae',
    'aggregate': '聚合',
    'qodercn': 'QoderCN',
    'opencode': 'opencode',
    'codebuddy': 'CodeBuddy',
    'jethub': 'JetHub',
  };
  if (ch.isEmpty) return '其他';
  return zh[ch] ?? ch;
}

/// 可复用的分组模型面板。
///
/// 聊天输入框的弹出菜单、设置里的「正文写作模型」都用它 ——
/// 两处各写一套的话，分组规则迟早会漂移成不一样。
class ModelMenu extends StatefulWidget {
  const ModelMenu({
    super.key,
    required this.state,
    required this.selected,
    required this.onPick,
    this.onSettings,
    this.maxHeight = 430,
  });

  final AppState state;

  /// 当前选中的模型引用（`provider/modelId`）。决定「当前」标记与默认展开哪组。
  final String? selected;

  /// 选中某个模型。isSelected 表示点的就是当前这个 ——
  /// 弹出菜单用它改成"打开档位设置"，设置页里则忽略。
  final void Function(String ref, bool isSelected) onPick;

  /// 右上角齿轮；为 null 时不显示（嵌在设置弹窗里没必要再跳一层）。
  final VoidCallback? onSettings;

  final double maxHeight;

  @override
  State<ModelMenu> createState() => _ModelMenuState();
}

class _ModelMenuState extends State<ModelMenu> {
  /// 用户手动改过展开状态的分组。没记过的按「含当前模型就展开」来算 ——
  /// 不靠"首次 build 时播种"那种写法：popup 有时会在取到数据之前先 build 一次，
  /// 播种就落空，表现是"当前所在那组也没展开"（真踩过）。
  final Map<String, bool> _open = {};
  final TextEditingController _q = TextEditingController();

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  /// 把厂商 + 渠道拆成可折叠的分组；当前模型所在组排最前。
  List<_Group> _groups() {
    final out = <_Group>[];
    for (final p in widget.state.providers) {
      if (!p.hasKey || p.models.isEmpty) continue;
      final buckets = <String, List<(String, ModelInfo)>>{};
      for (final m in p.models) {
        final i = m.id.indexOf('/');
        final ch = i > 0 ? m.id.substring(0, i) : '';
        buckets.putIfAbsent(ch, () => []).add(('${p.id}/${m.id}', m));
      }
      if (buckets.length <= 1) {
        out.add(_Group(
            p.id, p.label, [for (final e in buckets.values) ...e]));
      } else {
        for (final e in buckets.entries) {
          out.add(_Group('${p.id}::${e.key}',
              '${p.label} · ${_channelName(e.key)}', e.value));
        }
      }
    }
    final active = widget.selected;
    if (active != null) {
      final i = out.indexWhere((g) => g.models.any((x) => x.$1 == active));
      if (i > 0) out.insert(0, out.removeAt(i));
    }
    return out;
  }

  List<_Group> _filtered(List<_Group> all) {
    final q = _q.text.trim().toLowerCase();
    if (q.isEmpty) return all;
    final out = <_Group>[];
    for (final g in all) {
      final hit = [
        for (final e in g.models)
          if (e.$2.label.toLowerCase().contains(q) ||
              e.$1.toLowerCase().contains(q))
            e
      ];
      if (hit.isNotEmpty) out.add(_Group(g.key, g.label, hit));
    }
    return out;
  }

  bool _expanded(_Group g) {
    if (_q.text.trim().isNotEmpty) return true;      // 搜索时全部摊开
    final manual = _open[g.key];
    if (manual != null) return manual;               // 手动点过就听用户的
    return g.models.any((x) => x.$1 == widget.selected);
  }

  @override
  Widget build(BuildContext context) {
    final all = _groups();
    final shown = _filtered(all);
    final total = all.fold<int>(0, (n, g) => n + g.models.length);

    var rows = 0;
    for (final g in shown) {
      rows += 1;
      if (_expanded(g)) rows += g.models.length;
    }
    final height = math.min(widget.maxHeight, math.max(190.0, rows * 27.0 + 118));

    return SizedBox(
      width: 300,
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 6, 4),
            child: Row(
              children: [
                Text('选择模型', style: ui(11.5, weight: FontWeight.w600)),
                const SizedBox(width: 6),
                Text('$total 个 · ${all.length} 组',
                    style: ui(9.5, color: T.textFaint)),
                const Spacer(),
                if (widget.onSettings != null)
                  Tooltip(
                    message: '当前模型设置',
                    child: InkWell(
                      onTap: widget.onSettings,
                      borderRadius: BorderRadius.circular(4),
                      child: const Padding(
                        padding: EdgeInsets.all(3),
                        child: BrushIcon(Icons.settings_outlined,
                            size: 14, color: T.textFaint),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          _search(),
          const Divider(height: 1, color: T.border),
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Text(
                        _q.text.trim().isEmpty ? '还没有可用模型' : '没有匹配的模型',
                        style: ui(11, color: T.textFaint)),
                  )
                : ListView(
                    padding: const EdgeInsets.only(bottom: 6),
                    children: [
                      for (final g in shown) ...[
                        _header(g),
                        if (_expanded(g))
                          for (final e in g.models) _row(context, e.$1, e.$2),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _search() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 2, 10, 8),
      child: SizedBox(
        height: 28,
        child: TextField(
          controller: _q,
          onChanged: (_) => setState(() {}),
          style: ui(11),
          cursorHeight: 12,
          textAlignVertical: TextAlignVertical.center,
          decoration: InputDecoration(
            isDense: true,
            hintText: '搜模型名 / 渠道',
            hintStyle: ui(10.5, color: T.textFaint),
            prefixIcon: const Padding(
              padding: EdgeInsets.only(left: 8, right: 4),
              child: Icon(Icons.search, size: 13, color: T.textFaint),
            ),
            prefixIconConstraints:
                const BoxConstraints(minWidth: 0, minHeight: 0),
            contentPadding: const EdgeInsets.symmetric(vertical: 4),
            filled: true,
            fillColor: T.surface,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(5),
              borderSide: const BorderSide(color: T.inkLine),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(5),
              borderSide: const BorderSide(color: T.inkLine),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(5),
              borderSide: const BorderSide(color: T.accent),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(_Group g) {
    final open = _expanded(g);
    final holdsActive = g.models.any((x) => x.$1 == widget.selected);
    return InkWell(
      onTap: () => setState(() => _open[g.key] = !_expanded(g)),
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 7, 12, 5),
        child: Row(
          children: [
            AnimatedRotation(
              turns: open ? 0 : -0.25,
              duration: const Duration(milliseconds: 120),
              child: const BrushIcon(Icons.expand_more,
                  size: 14, color: T.textFaint),
            ),
            const SizedBox(width: 3),
            Expanded(
              child: Text(
                g.label.toUpperCase(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(9, color: T.textFaint, weight: FontWeight.w600),
              ),
            ),
            if (holdsActive) ...[
              Text('当前', style: ui(8.5, color: T.accent, weight: FontWeight.w600)),
              const SizedBox(width: 6),
            ],
            Text('${g.models.length}', style: ui(9, color: T.textFaint)),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, String ref, ModelInfo m) {
    final sel = widget.selected == ref;
    final pref = widget.state.prefOf(ref);
    return InkWell(
      onTap: () => widget.onPick(ref, sel),
      child: Container(
        padding: const EdgeInsets.fromLTRB(26, 6, 12, 6),
        color: sel ? T.inkSoft : Colors.transparent,
        child: Row(
          children: [
            Expanded(
              child: Text(
                m.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(11.5,
                    color: sel ? T.text : T.textDim,
                    weight: sel ? FontWeight.w600 : FontWeight.w400),
              ),
            ),
            if (m.caps.contains('reasoning'))
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text('R',
                    style: ui(8.5, color: T.blue, weight: FontWeight.w700)),
              ),
            if (pref.ctx == '1m')
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text('1M',
                    style:
                        ui(8.5, color: T.accent, weight: FontWeight.w600)),
              ),
            BrushIcon(
              sel ? Icons.check : Icons.chevron_right,
              size: sel ? 14 : 12,
              color: sel ? T.accent : T.textFaint,
            ),
          ],
        ),
      ),
    );
  }
}

/// 当前模型的档位设置：上下文档位 + 推理强度。
Future<void> showModelSettings(BuildContext context, AppState state, String ref) async {
  final model = _modelOf(state, ref);
  final provider = state.providers.where((p) => ref.startsWith('${p.id}/')).toList();
  final pref = state.prefOf(ref);
  final supportsReasoning = model?.caps.contains('reasoning') ?? false;

  // 没设过档位时，默认选模型真实窗口对应的那档
  var ctx = state.modelPrefs.containsKey(ref)
      ? pref.ctx
      : ((model?.ctxIn ?? 0) >= 1000000 ? '1m' : '300k');
  var effort = pref.effort;
  var drafter = state.drafterModel;
  String? error;
  var saving = false;

  await showDialog<void>(
    context: context,
    builder: (dialogCtx) => StatefulBuilder(
      builder: (ctxBuilder, setLocal) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(T.radius),
          side: const BorderSide(color: T.borderStrong),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('模型设置', style: ui(14, weight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(
              '${provider.isEmpty ? '' : '${provider.first.label} · '}${model?.label ?? ref}',
              style: ui(10.5, color: T.textFaint),
            ),
          ],
        ),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _label('上下文窗口',
                  '圆饼按它算占比；单次预算是它的一半'),
              _seg<String>(
                options: const [('300k', '300K'), ('1m', '1M')],
                value: ctx,
                onPick: (v) => setLocal(() => ctx = v),
              ),
              const SizedBox(height: 4),
              Text(
                ctx == '1m' ? '单次上限 500k token' : '单次上限 150k token',
                style: ui(9.5, color: T.textFaint),
              ),
              const SizedBox(height: 16),
              _label('推理强度', supportsReasoning ? '随请求发送 reasoning_effort' : '当前模型未标记推理能力'),
              _seg<String>(
                options: const [('low', '低'), ('medium', '中'), ('high', '高')],
                value: effort,
                enabled: supportsReasoning,
                onPick: (v) => setLocal(() => effort = v),
              ),
              const SizedBox(height: 4),
              // 说明只留「能不能发」这一个事实，去重：上面 _label 的副标题已经讲过
              Row(
                children: [
                  const Spacer(),
                  if (effort.isNotEmpty && supportsReasoning)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: Size.zero,
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => setLocal(() => effort = ''),
                      child: Text('不指定', style: ui(9.5, color: T.textDim)),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Text('正文写作模型', style: ui(11.5, color: T.textDim)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('写正文最吃模型能力，可以单独用一个更强的',
                        style: ui(9.5, color: T.textFaint)),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // 原来这里是 DropdownButtonFormField —— 176 个模型平铺在一个
              // 下拉里，滚到崩溃还看不出渠道。改成和聊天输入框同一个分组面板。
              _drafterField(
                dialogCtx,
                state,
                ref,
                drafter,
                (next) async {
                  setLocal(() => drafter = next);
                  try {
                    await state.setDrafterModel(next);
                  } catch (e) {
                    setLocal(() => error = '$e');
                  }
                },
              ),
              if (error != null) ...[
                const SizedBox(height: 10),
                Text(error!, style: ui(10.5, color: T.red, height: 1.5)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(ctxBuilder),
            child: Text('取消', style: ui(12, color: T.textDim)),
          ),
          TextButton(
            onPressed: saving
                ? null
                : () async {
                    setLocal(() {
                      saving = true;
                      error = null;
                    });
                    try {
                      await state.setModelPref(ref, ctx: ctx, effort: effort);
                      if (ctxBuilder.mounted) Navigator.pop(ctxBuilder);
                    } catch (e) {
                      if (ctxBuilder.mounted) {
                        setLocal(() {
                          saving = false;
                          error = '$e';
                        });
                      }
                    }
                  },
            child: Text('保存', style: ui(12, color: T.accent, weight: FontWeight.w600)),
          ),
        ],
      ),
    ),
  );
}

/// 设置里的「正文写作模型」入口：显示当前选择，点开是同一套分组面板。
Widget _drafterField(
  BuildContext context,
  AppState state,
  String mainRef,
  String value,
  ValueChanged<String> onChanged,
) {
  final label = value.isEmpty
      ? '跟随主模型（${_modelOf(state, mainRef)?.label ?? mainRef}）'
      : _refLabel(state, value);
  return InkWell(
    onTap: () async {
      final picked = await _pickDrafter(context, state, value);
      if (picked != null) onChanged(picked);
    },
    borderRadius: BorderRadius.circular(6),
    child: Container(
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: T.inkLine),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(11)),
          ),
          const BrushIcon(Icons.expand_more, size: 14, color: T.textFaint),
        ],
      ),
    ),
  );
}

String _refLabel(AppState state, String ref) {
  for (final p in state.providers) {
    for (final m in p.models) {
      if ('${p.id}/${m.id}' == ref) return '${p.label} · ${m.label}';
    }
  }
  return ref;
}

/// 选正文写作模型。返回 '' 表示「跟随主模型」，null 表示取消。
Future<String?> _pickDrafter(
    BuildContext context, AppState state, String current) {
  return showDialog<String>(
    context: context,
    builder: (dialogCtx) => Dialog(
      backgroundColor: T.surfaceAlt,
      insetPadding: const EdgeInsets.all(24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: T.borderStrong),
      ),
      child: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () => Navigator.pop(dialogCtx, ''),
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                child: Row(
                  children: [
                    Expanded(
                      child: Text('跟随主模型',
                          style: ui(11.5, color: T.textDim)),
                    ),
                    if (current.isEmpty)
                      const BrushIcon(Icons.check, size: 14, color: T.accent),
                  ],
                ),
              ),
            ),
            const Divider(height: 1, color: T.border),
            SizedBox(
              height: 400,
              child: ModelMenu(
                state: state,
                selected: current.isEmpty ? state.activeModel : current,
                maxHeight: 400,
                onPick: (ref, _) => Navigator.pop(dialogCtx, ref),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _label(String title, String hint) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      children: [
        Text(title, style: ui(11, weight: FontWeight.w600, color: T.text)),
        const SizedBox(width: 6),
        Expanded(
          child: Text(hint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ui(9.5, color: T.textFaint)),
        ),
      ],
    ),
  );
}

Widget _seg<V>({
  required List<(V, String)> options,
  required V value,
  required ValueChanged<V> onPick,
  bool enabled = true,
}) {
  return Container(
    padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(
      color: T.surface,
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: T.inkLine),
    ),
    child: Row(
      children: [
        for (final (v, label) in options)
          Expanded(
            child: InkWell(
              onTap: enabled ? () => onPick(v) : null,
              borderRadius: BorderRadius.circular(4),
              child: Container(
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: v == value ? T.inkSoft : Colors.transparent,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  label,
                  style: ui(11.5,
                      color: !enabled
                          ? T.textFaint
                          : (v == value ? T.accent : T.textDim),
                      weight: v == value ? FontWeight.w600 : FontWeight.w400),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}
