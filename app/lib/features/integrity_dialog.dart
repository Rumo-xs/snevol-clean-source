import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import '../core/ink_ui.dart';

/// 书库体检：把「目录里记的书」和「盘上的文件」对一遍账。
///
/// 为什么放在书库页而不是设置里：这些问题的表现是「某本书打不开 / 章节不见了 /
/// 字数不对」，用户当时就在书库这一屏，让他离开现场去设置里找工具，找不到。
///
/// 交互上只有两个动作：扫一次、修一次。修复是**幂等**的，随时可以再扫。
Future<void> showIntegrityDialog(BuildContext context, AppState state) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _IntegrityDialog(state: state),
  );
}

class _IntegrityDialog extends StatefulWidget {
  const _IntegrityDialog({required this.state});

  final AppState state;

  @override
  State<_IntegrityDialog> createState() => _IntegrityDialogState();
}

class _IntegrityDialogState extends State<_IntegrityDialog> {
  Map<String, dynamic>? _scan;
  Map<String, dynamic>? _repair;
  String _error = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _runScan();
  }

  Future<void> _runScan() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final data = await widget.state.client.integrityScan();
      if (!mounted) return;
      setState(() {
        _scan = data;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '扫描失败：$e';
        _busy = false;
      });
    }
  }

  Future<void> _runRepair() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final data = await widget.state.client.integrityRepair();
      if (!mounted) return;
      setState(() {
        _repair = data;
        _busy = false;
      });
      await widget.state.loadProjects();   // 书名/章节数可能变了
      await _runScan();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '修复失败：$e';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final summary = (_scan?['summary'] as Map?)?.cast<String, dynamic>();
    final rows = ((_scan?['projects'] as List?) ?? [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .where((r) => (r['issues'] as List?)?.isNotEmpty ?? false)
        .toList()
      ..sort((a, b) => _weight(b).compareTo(_weight(a)));
    final problems = summary == null
        ? 0
        : ((summary['errors'] as num?)?.toInt() ?? 0) +
            ((summary['warnings'] as num?)?.toInt() ?? 0);

    return AlertDialog(
      backgroundColor: T.surfaceAlt,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(T.radius),
        side: const BorderSide(color: T.border),
      ),
      title: Row(
        children: [
          const InkSectionTitle('书库体检', size: 16),
          const SizedBox(width: 10),
          if (summary != null)
            Text(
              '${summary['projects']} 本 · ${summary['chapters']} 章 · '
              '${summary['words']} 字',
              style: ui(11, color: T.textFaint),
            ),
        ],
      ),
      content: SizedBox(
        width: 620,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_busy)
              LinearProgressIndicator(
                minHeight: 2,
                backgroundColor: T.hairline,
                valueColor: AlwaysStoppedAnimation(T.accent),
              ),
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error, style: ui(11.5, color: T.red)),
              ),
            if (_repair != null) _repairBanner(),
            const SizedBox(height: 10),
            Expanded(child: _list(rows, problems)),
            const SizedBox(height: 6),
            Text(
              '孤儿正文只会被挪到 chapters/_orphan/，不会删；'
              '缺失的正文补空文件（原内容不可恢复，但这一章不会再“消失”）。',
              style: ui(10.5, color: T.textFaint, height: 1.7),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text('关闭', style: ui(13, color: T.textDim)),
        ),
        TextButton(
          onPressed: _busy ? null : _runScan,
          child: Text('重新扫描', style: ui(12, color: T.textDim)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: problems > 0 ? T.accent : T.inkSoft,
            foregroundColor: problems > 0 ? T.onAccent : T.textDim,
          ),
          onPressed: (_busy || problems == 0) ? null : _runRepair,
          child: Text(
            problems > 0 ? '修复 $problems 项' : '没有问题',
            style: ui(12, weight: FontWeight.w600),
          ),
        ),
      ],
    );
  }

  Widget _list(List<Map<String, dynamic>> rows, int problems) {
    if (_busy && _scan == null) {
      return Center(child: Text('正在对账…', style: ui(12, color: T.textDim)));
    }
    if (problems == 0) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.check_circle_outline, size: 26, color: T.green),
            const SizedBox(height: 8),
            Text('目录和磁盘对得上，没有发现问题',
                style: ui(12, color: T.textDim)),
          ],
        ),
      );
    }
    return ListView.separated(
      itemCount: rows.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (_, i) {
        final row = rows[i];
        final issues = ((row['issues'] as List?) ?? [])
            .map((e) => (e as Map).cast<String, dynamic>())
            .toList();
        return Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: T.surface,
            borderRadius: BorderRadius.circular(T.radiusSm),
            border: Border.all(color: T.inkLineFaint),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      (row['title'] as String?) ?? (row['project_id'] as String? ?? ''),
                      style: ui(12.5, weight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    '${row['chapters'] ?? 0} 章 / ${row['words'] ?? 0} 字',
                    style: ui(10, color: T.textFaint),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              ...issues.map(_issueLine),
            ],
          ),
        );
      },
    );
  }

  Widget _issueLine(Map<String, dynamic> issue) {
    final level = (issue['level'] as String?) ?? 'info';
    final color = switch (level) {
      'error' => T.red,
      'warn' => T.accentDim,
      _ => T.textFaint,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 5, right: 7),
            width: 5,
            height: 5,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          Expanded(
            child: Text(
              (issue['detail'] as String?) ?? (issue['code'] as String? ?? ''),
              style: ui(11, color: T.textDim, height: 1.6),
            ),
          ),
        ],
      ),
    );
  }

  Widget _repairBanner() {
    final before = (_repair?['before'] as Map?)?.cast<String, dynamic>();
    final after = (_repair?['after'] as Map?)?.cast<String, dynamic>();
    final fixed = ((_repair?['repaired'] as List?) ?? [])
        .expand((e) => ((e as Map)['fixed'] as List?) ?? [])
        .length;
    if (before == null || after == null) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: T.green.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(T.radiusSm),
      ),
      child: Text(
        '已修 $fixed 项：错误 ${before['errors']} → ${after['errors']}，'
        '警告 ${before['warnings']} → ${after['warnings']}',
        style: ui(11, color: T.green, height: 1.5),
      ),
    );
  }

  int _weight(Map<String, dynamic> row) => ((row['issues'] as List?) ?? [])
      .where((e) => (e as Map)['level'] == 'error')
      .length;
}
