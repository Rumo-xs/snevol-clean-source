import 'package:flutter/material.dart';

import '../core/theme.dart';

/// 厂商页里两个小确认框：改 ID 复制、确认删除。
///
/// 单独成文件是因为它们和"页面怎么排版"无关，只是两段带副作用的问答；
/// 塞回页面里会让那一屏多出 100 行与布局无关的代码。
Future<String?> promptNewProviderId(BuildContext context, String initial) {
  final ctrl = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: T.surfaceAlt,
      title: Text('复制厂商', style: ui(14, weight: FontWeight.w600)),
      content: SizedBox(
        width: 320,
        child: TextField(
          controller: ctrl,
          autofocus: true,
          style: ui(12.5),
          decoration: const InputDecoration(labelText: '新 ID'),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(), child: Text('取消', style: ui(12))),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
          child: Text('复制', style: ui(12)),
        ),
      ],
    ),
  );
}

Future<bool> confirmDeleteProvider(BuildContext context, String label) async {
  final sure = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: T.surfaceAlt,
      title: Text('删除 $label？', style: ui(14, weight: FontWeight.w600)),
      content: Text('只删用户层的配置，出厂声明还在。', style: ui(12, color: T.textDim)),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text('取消', style: ui(12))),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text('删除', style: ui(12, color: T.red)),
        ),
      ],
    ),
  );
  return sure == true;
}
