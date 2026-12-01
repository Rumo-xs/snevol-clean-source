import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 从上游拉模型清单并多选。网关的模型名常带 provider 前缀、几百条，
/// 手抄不现实 —— 这个对话框就是为这件事存在的。
class RemoteModelsDialog extends StatefulWidget {
  const RemoteModelsDialog({
    super.key,
    required this.providerLabel,
    required this.loader,
    this.existing = const {},
  });

  final String providerLabel;
  final Future<Map<String, dynamic>> Function() loader;

  /// 已经在列表里的上游名，显示为「已添加」且不可再选。
  final Set<String> existing;

  @override
  State<RemoteModelsDialog> createState() => _RemoteModelsDialogState();
}

class _RemoteModelsDialogState extends State<RemoteModelsDialog> {
  bool _loading = true;
  String? _error;
  List<String> _all = const [];
  final Set<String> _selected = {};
  String _filter = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await widget.loader();
      if (!mounted) return;
      if (r['ok'] != true) {
        setState(() {
          _loading = false;
          _error = '${r['code'] ?? 'error'}: ${r['message'] ?? ''}';
        });
        return;
      }
      final list = ((r['models'] as List?) ?? [])
          .map((e) => ((e as Map)['id'] ?? '').toString())
          .where((s) => s.isNotEmpty)
          .toList();
      setState(() {
        _all = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  List<String> get _filtered {
    if (_filter.trim().isEmpty) return _all;
    final q = _filter.toLowerCase();
    return _all.where((s) => s.toLowerCase().contains(q)).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: T.surfaceAlt,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(T.radius),
        side: const BorderSide(color: T.border),
      ),
      child: SizedBox(
        width: 580,
        height: 620,
        child: Column(
          children: [
            _header(),
            const Divider(height: 1, color: T.border),
            if (!_loading && _error == null) _searchBar(),
            Expanded(child: _body()),
            if (!_loading && _error == null) const Divider(height: 1, color: T.border),
            _footer(),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 13, 10, 11),
      child: Row(
        children: [
          const BrushIcon(Icons.cloud_download_outlined, size: 16, color: T.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '从 ${widget.providerLabel} 拉取模型',
              style: ui(13.5, weight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (!_loading && _error == null)
            Text(
              '${_all.length} 个 · 已有 ${_all.where(widget.existing.contains).length}',
              style: ui(11, color: T.textFaint),
            ),
          const SizedBox(width: 6),
          InkWell(
            onTap: () => Navigator.of(context).pop(),
            borderRadius: BorderRadius.circular(4),
            child: const Padding(
              padding: EdgeInsets.all(5),
              child: BrushIcon(Icons.close, size: 16, color: T.textDim),
            ),
          ),
        ],
      ),
    );
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      child: TextField(
        autofocus: true,
        style: ui(12.5),
        onChanged: (v) => setState(() => _filter = v),
        decoration: InputDecoration(
          hintText: '筛选，例如 deepseek / kimi / free',
          isDense: true,
          prefixIcon: const BrushIcon(Icons.search, size: 15, color: T.textFaint),
          prefixIconConstraints: const BoxConstraints(minWidth: 34),
          contentPadding: const EdgeInsets.symmetric(vertical: 8),
          hintStyle: ui(11.5, color: T.textFaint),
        ),
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.8, color: T.accent),
        ),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(18),
        child: Text(_error!, style: ui(11.5, color: T.red, height: 1.7)),
      );
    }
    final items = _filtered;
    if (items.isEmpty) {
      return Center(child: Text('没有匹配的模型', style: ui(12, color: T.textFaint)));
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      itemCount: items.length,
      itemBuilder: (_, i) {
        final id = items[i];
        final added = widget.existing.contains(id);
        final on = _selected.contains(id);
        return InkWell(
          onTap: added
              ? null
              : () => setState(() {
                    on ? _selected.remove(id) : _selected.add(id);
                  }),
          borderRadius: BorderRadius.circular(5),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: on ? T.inkSoft : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Row(
              children: [
                BrushIcon(
                  added
                      ? Icons.check_circle_outline
                      : (on ? Icons.check_box : Icons.check_box_outline_blank),
                  size: 15,
                  color: added ? T.green : (on ? T.accent : T.textFaint),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    id,
                    style: ui(11.5,
                        color: added ? T.textFaint : T.text)
                        .copyWith(fontFamily: 'Consolas'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (added)
                  Text('已添加', style: ui(9.5, color: T.green)),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _footer() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Row(
        children: [
          Text('已选 ${_selected.length}', style: ui(11.5, color: T.textDim)),
          const SizedBox(width: 10),
          if (!_loading && _error == null)
            TextButton(
              onPressed: () => setState(() => _selected.addAll(
                    _filtered.where((e) => !widget.existing.contains(e)),
                  )),
              child: Text('全选未添加', style: ui(11, color: T.textFaint)),
            ),
          const Spacer(),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text('取消', style: ui(12, color: T.textDim)),
          ),
          const SizedBox(width: 6),
          SizedBox(
            height: 30,
            child: FilledButton(
              onPressed: _selected.isEmpty
                  ? null
                  : () => Navigator.of(context).pop(_selected.toList()),
              style: FilledButton.styleFrom(
                backgroundColor: T.accent,
                foregroundColor: T.onAccent,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(T.radiusSm),
                ),
              ),
              child: Text('添加',
                  style: ui(12.5,
                      weight: FontWeight.w600, color: T.onAccent)),
            ),
          ),
        ],
      ),
    );
  }
}
