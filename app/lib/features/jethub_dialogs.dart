import 'package:flutter/material.dart';

import '../core/ink_ui.dart';
import '../core/jethub_client.dart';
import '../core/theme.dart';

/// 账号卡浮层：点账号卡弹出，看积分构成、订阅包，并当场签到。
///
/// 只读展示 + 一个外部动作（签到）。签到按用户要求直接执行，不做二次确认；
/// 关掉浮层不会中断已经发出的请求。
Future<void> showJethubAccountDialog(
  BuildContext context, {
  required JethubAccount account,
  required VoidCallback onCheckin,
}) {
  return showDialog<void>(
    context: context,
    barrierColor: const Color(0x33201E1A),
    builder: (ctx) => Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: InkPanel(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _header(account),
              const SizedBox(height: 14),
              _kv('账号', account.id),
              _kv('凭证', account.expiry == null
                  ? '长期有效'
                  : '${_date(account.expiry!)} 到期${account.refreshable ? ' · 可刷新' : ''}'),
              _kv('状态', account.enabled ? '已开启，参与路由' : '已关闭，不参与路由'),
              const SizedBox(height: 12),
              _credits(account),
              if (account.packages.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text('订阅包', style: ui(10.5, color: T.textFaint)),
                const SizedBox(height: 6),
                for (final p in account.packages.take(5))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            p.name.isEmpty ? '(未命名包)' : p.name,
                            style: ui(10.5, color: T.textDim),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text('${p.remaining} / ${p.total}',
                            style: ui(10.5, color: p.active ? T.green : T.textFaint)),
                        if (p.cycleEnd.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Text(p.cycleEnd.split(' ').first,
                              style: ui(10, color: T.textFaint)),
                        ],
                      ],
                    ),
                  ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: InkButton(
                      label: '签到（本渠道）',
                      kind: InkButtonKind.ink,
                      expand: true,
                      onTap: () {
                        onCheckin();
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  InkButton(
                    label: '关闭',
                    onTap: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget _header(JethubAccount account) {
  return Row(
    children: [
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          color: account.enabled ? T.green : T.textFaint,
          shape: BoxShape.circle,
        ),
      ),
      const SizedBox(width: 9),
      Expanded(child: Text(account.nickname, style: ui(15, weight: FontWeight.w600))),
      Text(
        account.creditsKnown ? '可用积分 ${JethubAccount.fmt(account.credits)}' : '积分未查询',
        style: number(16, color: account.creditsKnown ? T.text : T.textFaint),
      ),
    ],
  );
}

Widget _kv(String k, String v) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(width: 52, child: Text(k, style: ui(10.5, color: T.textFaint))),
        Expanded(child: Text(v, style: ui(11, color: T.textDim, height: 1.6))),
      ],
    ),
  );
}

Widget _credits(JethubAccount account) {
  // 这里的"可用"必须用后端算好的汇总值：它是**所有**订阅包 remaining 之和。
  // 早期版本拿展示用的前 8 条再加，前 8 条恰好都是过期包，于是显示成 0。
  return Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
    decoration: BoxDecoration(
      color: const Color(0x0F2A2723),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('积分构成', style: ui(10.5, color: T.textFaint)),
        const SizedBox(height: 4),
        Text(
          account.creditsKnown
              ? '可用 ${JethubAccount.fmt(account.available)} · 共 ${account.packageCount} 个订阅包'
                  '（${account.activeCount} 个在周期内）'
              : '未查询积分',
          style: ui(11, color: T.textDim, height: 1.7),
        ),
      ],
    ),
  );
}

String _date(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
