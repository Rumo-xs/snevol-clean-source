import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';

/// 知识库资料的版本历史。
///
/// 数据来自引擎的内容寻址版本库（`revs.dart`）：每条是「谁在什么时候改的」，
/// 点开看那一版相对上一版改了哪些行，能一键回退。回退本身也记一版，
/// 所以「恢复错了」可以再恢复回来。
class KnowledgeHistoryDialog extends StatefulWidget {
  const KnowledgeHistoryDialog({
    super.key,
    required this.state,
    required this.doc,
    this.onRestored,
  });

  final AppState state;
  final KnowledgeDocInfo doc;
  final Future<void> Function()? onRestored;

  @override
  State<KnowledgeHistoryDialog> createState() => _KnowledgeHistoryDialogState();
}

class _KnowledgeHistoryDialogState extends State<KnowledgeHistoryDialog> {
  List<Map<String, dynamic>> _revs = const [];
  int _open = -1;
  List<String> _diff = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;

  String? get _pid => widget.state.currentProject?.id;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final pid = _pid;
    if (pid == null) return;
    setState(() => _loading = true);
    try {
      final list =
          await widget.state.client.knowledgeRevisions(pid, widget.doc.id);
      if (!mounted) return;
      setState(() {
        _revs = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _openDiff(int i) async {
    final pid = _pid;
    if (pid == null) return;
    if (_open == i) {
      setState(() {
        _open = -1;
        _diff = const [];
      });
      return;
    }
    setState(() {
      _open = i;
      _diff = const [];
    });
    final rev = '${_revs[i]['rev'] ?? ''}';
    // 与「上一版」比：列表是新的在前，所以上一版是 i+1
    final prev = i + 1 < _revs.length ? '${_revs[i + 1]['rev'] ?? ''}' : '';
    try {
      final lines = await widget.state.client
          .knowledgeDiff(pid, widget.doc.id, a: prev, b: rev);
      if (!mounted || _open != i) return;
      setState(() => _diff = lines);
    } catch (e) {
      if (!mounted) return;
      setState(() => _diff = ['!读取差异失败：$e']);
    }
  }

  Future<void> _restore(String rev) async {
    final pid = _pid;
    if (pid == null || _busy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复到这一版？'),
        content: const Text('当前正文会被替换。恢复本身也会记一版，反悔可以再恢复回来。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('恢复')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.state.client.restoreKnowledge(pid, widget.doc.id, rev);
      await _load();
      await widget.onRestored?.call();
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已恢复，并记了一版')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('恢复失败：$e')));
    }
  }

  String _when(double ts) {
    final t = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    final now = DateTime.now();
    final hm =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    if (t.year == now.year && t.month == now.month && t.day == now.day) {
      return '今天 $hm';
    }
    return '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} $hm';
  }

  String _actor(String by) => switch (by) {
        'agent' => 'Agent',
        'ui.restore' => '回退',
        'import' => '导入',
        'ui' || '' => '你',
        _ => by,
      };

  @override
  Widget build(BuildContext context) {
    final title = widget.doc.title.isEmpty ? widget.doc.id : widget.doc.title;
    return Dialog(
      backgroundColor: T.surfaceAlt,
      insetPadding: const EdgeInsets.symmetric(horizontal: 60, vertical: 40),
      child: SizedBox(
        width: 760,
        height: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 10, 10),
              child: Row(
                children: [
                  Text('版本历史', style: ui(13, weight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(11, color: T.textFaint)),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.border),
            Expanded(
              child: _loading
                  ? const Center(child: Text('读取中…'))
                  : _error != null
                      ? Center(
                          child: Text(_error!,
                              style: ui(11.5, color: T.red), textAlign: TextAlign.center))
                      : _revs.isEmpty
                          ? Center(
                              child: Text('还没有版本记录（改动过才会产生）',
                                  style: ui(11.5, color: T.textFaint)))
                          : ListView.builder(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              itemCount: _revs.length,
                              itemBuilder: (_, i) => _row(i),
                            ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(int i) {
    final r = _revs[i];
    final ts = (r['ts'] as num?)?.toDouble() ?? 0;
    final by = '${r['by'] ?? ''}';
    final chars = (r['chars'] as num?)?.toInt() ?? 0;
    final prevChars = i + 1 < _revs.length
        ? ((_revs[i + 1]['chars'] as num?)?.toInt() ?? 0)
        : null;
    final delta = prevChars == null ? null : chars - prevChars;
    final tomb = r['tomb'] == true;
    final rev = '${r['rev'] ?? ''}';
    final open = _open == i;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => _openDiff(i),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 9, 12, 9),
            child: Row(
              children: [
                Icon(open ? Icons.expand_more : Icons.chevron_right,
                    size: 15, color: T.textFaint),
                const SizedBox(width: 4),
                SizedBox(
                  width: 96,
                  child: Text(_when(ts), style: ui(10.5, color: T.textDim)),
                ),
                SizedBox(
                  width: 70,
                  child: Text(_actor(by),
                      style: ui(10.5, color: by.startsWith('agent') ? T.blue : T.textDim)),
                ),
                if (tomb)
                  Text('已删除', style: ui(10.5, color: T.red))
                else
                  Text('$chars 字',
                      style: ui(10.5, color: T.textDim)),
                if (delta != null && delta != 0) ...[
                  const SizedBox(width: 6),
                  Text(delta > 0 ? '+$delta' : '$delta',
                      style: ui(10, color: delta > 0 ? T.green : T.red)),
                ],
                const Spacer(),
                if (!tomb && rev.isNotEmpty)
                  TextButton(
                    onPressed: _busy ? null : () => _restore(rev),
                    child: Text('恢复', style: ui(10.5, color: T.accent)),
                  ),
              ],
            ),
          ),
        ),
        if (open)
          Container(
            margin: const EdgeInsets.fromLTRB(36, 0, 16, 10),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: T.surface,
              borderRadius: BorderRadius.circular(T.radiusSm),
              border: Border.all(color: T.inkLine),
            ),
            child: _diff.isEmpty
                ? Text('读取差异…', style: ui(10.5, color: T.textFaint))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final line in _diff)
                        Text(
                          line,
                          style: ui(10.5, height: 1.6).copyWith(
                            color: line.startsWith('+')
                                ? T.green
                                : line.startsWith('-')
                                    ? T.red
                                    : T.textDim,
                            fontFamily: 'Consolas',
                          ),
                        ),
                    ],
                  ),
          ),
      ],
    );
  }
}
