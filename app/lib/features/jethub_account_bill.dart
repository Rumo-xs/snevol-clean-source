import 'package:flutter/material.dart';

import '../core/jethub_client.dart';
import '../core/theme.dart';

/// 账号卡片下面那一条可折叠账单。
///
/// 数据来自 `GET /v1/credits/ledger`（差分记账写进 `credit_ledger`）：
/// 每一轮任务一条，记 任务前余额、任务后余额、以及两者之差。
/// **第一次展开才去拉**，不预先请求 —— 账单对大多数时候是"想核对才看"的东西。
class JethubAccountBill extends StatefulWidget {
  const JethubAccountBill({
    super.key,
    required this.api,
    required this.channel,
    required this.accountId,
  });

  final JethubClient api;
  final String channel;
  final String accountId;

  @override
  State<JethubAccountBill> createState() => _JethubAccountBillState();
}

class _JethubAccountBillState extends State<JethubAccountBill> {
  bool _open = false;
  bool _loading = false;
  String _error = '';
  List<JethubLedgerEntry> _entries = const [];
  double _total = 0;
  int _count = 0;

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final page = await widget.api.ledger(
        channel: widget.channel,
        accountId: widget.accountId,
        limit: 20,
      );
      if (!mounted) return;
      setState(() {
        _entries = page.entries;
        _total = page.totalUsed;
        _count = page.count;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: () {
            setState(() => _open = !_open);
            if (_open && _entries.isEmpty && !_loading) _load();
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(2, 6, 2, 4),
            child: Row(
              children: [
                Icon(_open ? Icons.expand_more : Icons.chevron_right,
                    size: 14, color: T.textFaint),
                const SizedBox(width: 4),
                Text('账单', style: ui(10.5, color: T.textFaint)),
                if (_count > 0) ...[
                  const SizedBox(width: 6),
                  Text('$_count 笔 · 共 ${JethubAccount.fmt(_total)}',
                      style: ui(10.5, color: T.textDim)),
                ],
                const Spacer(),
                if (_loading)
                  Text('读取中…', style: ui(10, color: T.textFaint)),
              ],
            ),
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 2, 2, 8),
            child: _body(),
          ),
      ],
    );
  }

  Widget _body() {
    if (_error.isNotEmpty) {
      return Text('读账单失败：$_error', style: ui(10, color: T.red));
    }
    if (_loading && _entries.isEmpty) {
      return Text('正在读账单…', style: ui(10, color: T.textFaint));
    }
    if (_entries.isEmpty) {
      return Text(
        '还没有记账',
        style: ui(10, color: T.textFaint, height: 1.7),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final e in _entries.take(8)) _row(e),
        if (_entries.length > 8)
          Text('… 只显示最近 8 笔', style: ui(9.5, color: T.textFaint)),
      ],
    );
  }

  Widget _row(JethubLedgerEntry e) {
    final d = DateTime.fromMillisecondsSinceEpoch((e.ts * 1000).round());
    final stamp = '${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')} '
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          SizedBox(width: 78, child: Text(stamp, style: ui(9.5, color: T.textFaint))),
          Expanded(
            child: Text(
              '${e.task.isEmpty ? '任务' : e.task} · ${e.model.split('/').last}'
              // 走网关的那几笔分不到具体账号（宿主内部选号），标注清楚，
              // 否则用户会以为「我另一个号的钱怎么记到这里了」。
              '${e.isPool ? ' · 整池' : ''}',
              style: ui(10, color: T.textDim),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            '−${JethubAccount.fmt(e.used)}',
            style: ui(10.5, weight: FontWeight.w600, color: T.red),
          ),
        ],
      ),
    );
  }
}
