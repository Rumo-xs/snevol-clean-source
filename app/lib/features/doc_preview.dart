/// 排版预览：把当前正文按**文档模型**渲染一遍，只读。
///
/// 存在的意义不是"多一个预览窗"，而是**验证格式层真的能驱动富文本**：
/// 如果 `md → xml → 块 → Widget` 这条路能正确显示出粗体、斜体、图片对齐，
/// 那么后面把可编辑内核接上同一个 `parseBlocks` 就是水到渠成；
/// 如果这一步就画不出来，说明格式定义有问题，趁早改比换完内核再改便宜得多。
///
/// 只读、不改正文、不接编辑器，所以零风险。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:snevol_engine/snevol_engine.dart'
    show DocBlock, mdToXml, parseBlocks;

import '../core/app_state.dart';
import '../core/local_engine.dart';
import '../core/theme.dart';

Future<void> showDocPreview(BuildContext context, AppState state) async {
  final md = state.editor.text;
  if (md.trim().isEmpty) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('这一章还是空的', style: ui(12))));
    return;
  }
  final xml = mdToXml(md);
  final blocks = parseBlocks(xml);

  await showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.55),
    builder: (ctx) => Dialog(
      backgroundColor: T.paper,
      insetPadding: const EdgeInsets.all(40),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760, maxHeight: 760),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
              child: Row(
                children: [
                  Text('排版预览', style: ui(13, weight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Text(
                    '${blocks.length} 块 · 只读',
                    style: ui(10.5, color: T.textFaint),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    icon: const Icon(Icons.close, size: 16, color: T.textFaint),
                    tooltip: '关闭',
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.inkLineFaint),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.fromLTRB(36, 20, 36, 40),
                itemCount: blocks.length,
                itemBuilder: (_, i) => _block(ctx, state, blocks[i]),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _block(BuildContext context, AppState state, DocBlock b) {
  if (b.isImage) {
    final path = _resolve(state, b.src);
    final ok = path.isNotEmpty && File(path).existsSync();
    final maxW = 600.0 * (b.width / 100);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: switch (b.align) {
          'left' => CrossAxisAlignment.start,
          'right' => CrossAxisAlignment.end,
          _ => CrossAxisAlignment.center,
        },
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW),
              child: ok
                  ? Image.file(File(path), fit: BoxFit.contain)
                  : Container(
                      height: 80,
                      width: maxW,
                      color: T.bg,
                      alignment: Alignment.center,
                      child: Text(
                        '图片缺失：${b.src}',
                        style: ui(10.5, color: T.textFaint),
                      ),
                    ),
            ),
          ),
          if (b.caption.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(b.caption, style: ui(10.5, color: T.textFaint)),
          ],
        ],
      ),
    );
  }

  return Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: Align(
      alignment: switch (b.align) {
        'center' => Alignment.center,
        'right' => Alignment.centerRight,
        _ => Alignment.centerLeft,
      },
      child: Text.rich(
        TextSpan(
          children: [
            for (final s in b.spans)
              TextSpan(
                text: s.text,
                style: serif(16, height: 1.9).copyWith(
                  fontWeight: s.bold ? FontWeight.w700 : null,
                  fontStyle: s.italic ? FontStyle.italic : null,
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

String _resolve(AppState state, String rel) {
  if (rel.isEmpty) return '';
  if (rel.startsWith('http') || rel.startsWith('/') || rel.contains(':')) {
    return rel;
  }
  final root = LocalEngineHost.projectsRoot;
  final pid = state.currentProject?.id;
  if (root.isEmpty || pid == null) return '';
  return '$root/$pid/$rel'.replaceAll('\\', '/');
}
