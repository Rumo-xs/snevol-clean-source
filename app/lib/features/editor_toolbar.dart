import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import '../core/touch.dart';
import '../widgets/bar_buttons.dart';
import '../core/ink_icons.dart';
import 'audio_bar.dart';
import 'audio_studio_page.dart';
import 'find_replace_dialog.dart';

/// 正文工具栏。
///
/// 现在是**两栏**：左边音频（播放 / 进度 / 配音 / 音色），右边文字格式。
/// 中间一道竖向分隔，两栏等宽、各自向分隔线对齐 —— 视觉上是一条中线把
/// "写"和"听"分开，而不是一串按钮按功能混着排。
///
/// 为什么不用两个独立工具条：底部高度只有 40，多一条就等于把正文压掉一行。
class EditorToolbar extends StatelessWidget {
  const EditorToolbar({super.key, required this.state});

  final AppState state;

  /// 两栏各自的固定槽宽。相等才能让分隔线落在正中 —— 这是"对称"的实际含义。
  static double get _halfW => Touch.on ? 470 : 340;

  @override
  Widget build(BuildContext context) {
    final text = state.editor.text;
    final chars = text.replaceAll(RegExp(r'\s'), '').length;
    final hasChapter = state.currentChapterId != null;

    return SizedBox(
      height: Touch.barHeight,
      child: Stack(
        children: [
          Positioned.fill(
            // 右侧留出「字数 / 保存」，否则它们会压在文字按钮上
            right: Touch.on ? 150 : 140,
            child: Center(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: _halfW,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: AudioBar(
                          state: state,
                          onOpenDesk: () => openAudioStudio(context, state),
                        ),
                      ),
                    ),
                    const BarVDivider(),
                    SizedBox(
                      width: _halfW,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: _TextGroup(state: state, enabled: hasChapter),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Positioned(
            right: 6,
            top: 0,
            bottom: 0,
            child: Row(
              children: [
                if (state.toolbarNote.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 200),
                      child: Text(state.toolbarNote,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9.5, color: T.textDim)),
                    ),
                  )
                else if (state.dirty)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text('未保存', style: ui(9.5, color: T.accent)),
                  ),
                Text('$chars 字', style: ui(9.5, color: T.textFaint)),
                const SizedBox(width: 8),
                BarTextBtn(
                  label: '保存',
                  tip: '保存本章（Ctrl+S）',
                  enabled: hasChapter,
                  onTap: state.save,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TextGroup extends StatelessWidget {
  const _TextGroup({required this.state, required this.enabled});

  final AppState state;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        BarIconBtn(
          icon: Icons.undo,
          tip: '撤销（Ctrl+Z）',
          enabled: enabled,
          onTap: () => state.undoHistory.undo(),
        ),
        BarIconBtn(
          icon: Icons.redo,
          tip: '重做（Ctrl+Y）',
          enabled: enabled,
          onTap: () => state.undoHistory.redo(),
        ),
        const BarSep(),
        BarTextBtn(
          label: 'B',
          bold: true,
          tip: '加粗 **文字**（Ctrl+B）',
          enabled: enabled,
          onTap: () => state.wrapSelection('**', '**'),
        ),
        BarTextBtn(
          label: 'I',
          italic: true,
          tip: '斜体 *文字*（Ctrl+I）',
          enabled: enabled,
          onTap: () => state.wrapSelection('*', '*'),
        ),
        const BarSep(),
        BarIconBtn(
          icon: Icons.format_quote,
          tip: '引用（行首 >）',
          enabled: enabled,
          onTap: () => state.prefixLines('> '),
        ),
        BarIconBtn(
          icon: Icons.format_list_bulleted,
          tip: '无序列表（行首 -）',
          enabled: enabled,
          onTap: () => state.prefixLines('- '),
        ),
        BarIconBtn(
          icon: Icons.title,
          tip: '小标题（行首 ##）',
          enabled: enabled,
          onTap: () => state.prefixLines('## '),
        ),
        BarIconBtn(
          icon: Icons.horizontal_rule,
          tip: '分隔线',
          enabled: enabled,
          onTap: () => state.wrapSelection('\n\n---\n\n', ''),
        ),
        const BarSep(),
        PopupMenuButton<String>(
          tooltip: '首行缩进（Ctrl+Shift+I）',
          padding: EdgeInsets.zero,
          enabled: enabled,
          position: PopupMenuPosition.under,
          onSelected: (v) => _indent(context, v),
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'chapter',
              height: Touch.menuItem,
              child: Text('缩进当前章节', style: ui(11.5)),
            ),
            PopupMenuItem(
              value: 'book',
              height: Touch.menuItem,
              child: Text('缩进整本书', style: ui(11.5)),
            ),
          ],
          child: SizedBox(
            width: Touch.btnW,
            height: Touch.btnH,
            child: BrushIcon(Icons.format_indent_increase,
                size: Touch.iconSize, color: enabled ? T.textDim : T.textFaint),
          ),
        ),
        BarIconBtn(
          icon: Icons.find_replace,
          tip: '查找替换（Ctrl+F）',
          enabled: enabled,
          onTap: () => showFindReplace(context, state),
        ),
      ],
    );
  }

  Future<void> _indent(BuildContext context, String scope) async {
    if (scope == 'chapter') {
      final n = state.indentCurrent();
      state.note(n == 0 ? '已经是缩进状态' : '缩进了 $n 段');
      return;
    }
    final (hits, chapters) = await state.indentBook();
    state.note(hits == 0 ? '整本书都已缩进' : '整本书缩进 $hits 段（$chapters 章）');
  }
}
