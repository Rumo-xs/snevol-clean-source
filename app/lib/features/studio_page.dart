import '../core/agent_debug.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_state.dart';
import '../core/motion.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import '../core/touch.dart';
import 'audio_inline.dart';
import 'doc_preview.dart';
import 'editor_drag_select.dart';
import 'audio_studio_page.dart';
import 'inline_images.dart';
import 'chapter_setup_dialog.dart';
import 'resource_dialogs.dart';
import 'selection_gen_bar.dart';
import '../core/ink_icons.dart';
import '../widgets/page_header.dart';

class StudioPage extends StatelessWidget {
  const StudioPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true):
            state.saveCurrent,
      },
      child: Focus(
        autofocus: true,
        child: Column(
          children: [
            _DocBar(state: state),
            const Divider(height: 1, color: T.border),
            Expanded(
              // 页签只换主区域：章节栏、书签、快捷键都还在
              child: state.audioTab
                  ? (state.currentChapterId == null
                        ? const _NoDoc()
                        : AudioStudioPanel(state: state))
                  : (state.openPath == null && state.currentChapterId == null)
                  ? const _NoDoc()
                  : _EditorBody(state: state),
            ),
          ],
        ),
      ),
    );
  }
}

/// 正文 / 配音 两个页签。
///
/// 做成写作台内部的段控件，而不是另开一页：配音时的每一句话都来自正文，
/// 人需要随时切回去改一个字再切回来 —— 覆盖整页会把这条路断掉。
class _ModeSwitch extends StatelessWidget {
  const _ModeSwitch({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final hasChapter = state.currentChapterId != null;
    return Container(
      height: 30,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: T.bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: T.inkLine),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _seg('正文', !state.audioTab, () => state.setAudioTab(false)),
          _seg(
            '配音',
            state.audioTab,
            hasChapter ? () => state.setAudioTab(true) : null,
          ),
        ],
      ),
    );
  }

  Widget _seg(String label, bool on, VoidCallback? onTap) {
    final enabled = onTap != null;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        padding: const EdgeInsets.symmetric(horizontal: 11),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? T.surfaceAlt : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
          boxShadow: on
              ? [
                  BoxShadow(
                    color: T.shadow.withValues(alpha: 0.6),
                    blurRadius: 3,
                    offset: const Offset(0, 1),
                  ),
                ]
              : null,
        ),
        child: Text(
          label,
          style: ui(
            11,
            color: on
                ? T.text
                : (enabled ? T.textDim : T.textFaint.withValues(alpha: 0.6)),
            weight: on ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

class _DocBar extends StatelessWidget {
  const _DocBar({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final chapter = state.currentProject?.chapters
        .where((c) => c.id == state.currentChapterId)
        .toList();
    final name = chapter != null && chapter.isNotEmpty
        ? chapter.first.display
        : (state.openPath?.replaceAll('.md', '') ?? '未打开');
    final text = state.editor.text;
    final chars = text.replaceAll(RegExp(r'\s'), '').length;

    return PageHeader(
      title: name,
      // 这一栏是"当前稿件"，用一道朱砂竖条标出来
      leading: Container(
        width: 3,
        height: 26,
        decoration: BoxDecoration(
          color: T.accent,
          borderRadius: BorderRadius.circular(2),
        ),
      ),
      titleTrailing: state.dirty
          ? Container(
              width: 5,
              height: 5,
              decoration: const BoxDecoration(
                color: T.accent,
                shape: BoxShape.circle,
              ),
            )
          : null,
      meta: '$chars 字 · 自动保存',
      trailing: [
        // 页签放最前：它是"我在哪一屏"的开关，比操作按钮更基础
        _ModeSwitch(state: state),
        if (state.currentProject != null && state.currentChapterId != null) ...[
          _ToolButton(
            icon: Icons.fact_check_outlined,
            label: state.reviewRunning ? '审阅中' : '审阅',
            hint: '查状态矛盾 / 事实冲突 / 计划偏离',
            enabled: !state.reviewRunning,
            onTap: state.reviewCurrent,
          ),
          if (Touch.on) ...[
            _ToolButton(
              icon: Icons.text_decrease,
              label: '字${(state.editorZoom * 100).round()}%',
              hint: '缩小正文（当前 ${(state.editorZoom * 100).round()}%）',
              enabled: state.editorZoom > 0.8,
              onTap: () => state.setEditorZoom(state.editorZoom - 0.1),
            ),
            _ToolButton(
              icon: Icons.text_increase,
              label: '字＋',
              hint: '放大正文',
              enabled: state.editorZoom < 1.8,
              onTap: () => state.setEditorZoom(state.editorZoom + 0.1),
            ),
          ],
          _ToolButton(
            icon: Icons.history,
            label: '历史',
            hint: '查看快照并回滚',
            onTap: () => _openHistory(context, state),
          ),
        ],
        _MoreMenu(state: state),
        _ToolButton(
          icon: Icons.save_outlined,
          label: '保存',
          hint: 'Ctrl+S',
          enabled:
              (state.openPath != null || state.currentChapterId != null) &&
              state.dirty,
          onTap: state.saveCurrent,
        ),
      ],
    );
  }
}

class _ToolButton extends StatefulWidget {
  const _ToolButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.hint = '',
    this.enabled = true,
  });

  final IconData icon;
  final String label;
  final String hint;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_ToolButton> createState() => _ToolButtonState();
}

class _ToolButtonState extends State<_ToolButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final color = !widget.enabled ? T.textFaint : (_hover ? T.text : T.textDim);
    final body = MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.enabled ? widget.onTap : null,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: M.fast,
          curve: M.curve,
          // 手指按下去要有 40 高，鼠标不需要（30 就够）
          padding: EdgeInsets.symmetric(
            horizontal: Touch.on ? 12 : 9,
            vertical: Touch.on ? 9 : 5,
          ),
          decoration: BoxDecoration(
            color: _hover && widget.enabled
                ? T.surfaceHover
                : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
          ),
          child: Row(
            children: [
              BrushIcon(widget.icon, size: Touch.on ? 16 : 14, color: color),
              const SizedBox(width: 5),
              Text(widget.label, style: ui(Touch.on ? 13 : 12, color: color)),
            ],
          ),
        ),
      ),
    );
    // 之前 hint 只是存着没接上，等于没有提示。工具栏按钮一多，说明就必要了。
    if (widget.hint.isEmpty) return body;
    return Tooltip(message: widget.hint, child: body);
  }
}

class _EditorBody extends StatelessWidget {
  const _EditorBody({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    // 缩放交给工具栏按钮（见 PageHeader 的「字−/字+」）。
    // 不在画布上做双击/双指：双击会被 TextField 拿去选词，
    // 双指会被 SingleChildScrollView 的纵向手势抢走，两者都会"点着点着字被选中了"。
    return _body(context);
  }

  Widget _body(BuildContext context) {
    return DecoratedBox(
      // 正文区不再是整块纯色：上下有极轻的明暗，中间那栏像一张"纸"
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFF4F0E7), Color(0xFFEAE4D7)],
        ),
      ),
      // 桌面端 Scrollable 默认也可能把鼠标 pointer 拉进自己的拖动竞技场，
      // 一旦它赢了，EditableText 的拖选就抢不到 —— 表现就是"鼠标拖不中"。
      // 这里显式把 mouse 从滚动拖动里排除，滚动交给滚轮。
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: const {
            PointerDeviceKind.touch,
            PointerDeviceKind.stylus,
            PointerDeviceKind.invertedStylus,
            PointerDeviceKind.trackpad,
          },
        ),
        child: Scrollbar(
          child: SingleChildScrollView(
            child: Center(
              child: Container(
                constraints: const BoxConstraints(maxWidth: 760),
                decoration: const BoxDecoration(
                  color: T.paper,
                  border: Border(
                    left: BorderSide(color: T.hairline),
                    right: BorderSide(color: T.hairline),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(56, 36, 56, 120),
                  // 正文仍然是一个 TextField；音频胶囊浮在它上面。
                  // 拆成段落控件会毁掉撤销栈与输入法 —— 见 audio_inline.dart 顶部说明。
                  child: LayoutBuilder(
                    builder: (context, cons) {
                      final style = serif(16.5 * state.editorZoom);
                      state.audio.chapterText = state.editor.text;
                      return Stack(
                        clipBehavior: Clip.none,
                        children: [
                          // 用 EditableText 而不是 TextField：内联标记要通过
                          // `RenderEditable.getLocalRectForCaret` 取**真实**字符位置，
                          // 而 TextField 把内部的 EditableText 藏起来了。
                          // 这里没用 decoration（isCollapsed 本来就是零内边距），
                          // 只把 hint 手工补在下面。
                          Stack(
                            children: [
                              if (state.editor.text.isEmpty)
                                IgnorePointer(
                                  child: Text(
                                    '从这里开始写。',
                                    style: serif(16.5, color: T.textFaint),
                                  ),
                                ),
                              DragSelectLayer(
                                controller: state.editor,
                                editorKey: state.editorKey,
                                child: EditableText(
                                  key: state.editorKey,
                                  controller: state.editor,
                                  focusNode: state.editorFocus,
                                  undoController: state.undoHistory,
                                  onChanged: (_) => state.markDirty(),
                                  maxLines: null,
                                  // 桌面端鼠标拖选要靠这两个：不显式给 selectionControls，
                                  // EditableText 会退到 DefaultTextSelectionControls
                                  // （触屏那套），鼠标拖动拿不到 selection handle → 拖不中。
                                  enableInteractiveSelection: true,
                                  selectionControls:
                                      materialTextSelectionControls,
                                  keyboardType: TextInputType.multiline,
                                  cursorColor: T.accent,
                                  cursorWidth: 1.6,
                                  backgroundCursorColor: T.border,
                                  selectionColor: T.accent.withValues(
                                    alpha: 0.18,
                                  ),
                                  // 画布缩放：只动字号，不动 Transform —— 缩放可编辑文本
                                  // 会让光标与点选命中错位。
                                  style: style,
                                ),
                              ),
                            ],
                          ),
                          Positioned.fill(
                            child: InlineImageLayer(
                              state: state,
                              text: state.editor.text,
                              style: style,
                              width: cons.maxWidth,
                            ),
                          ),
                          Positioned.fill(
                            child: InlineAudioLayer(
                              state: state,
                              text: state.editor.text,
                              style: style,
                              width: cons.maxWidth,
                            ),
                          ),
                          // 选区生图浮条：放在最后，才能压在上面两层之上。
                          // 外面再包一层 IgnorePointer 是**双保险**：这一层绝不能
                          // 吃掉正文的鼠标事件（拖动选中靠的就是这些事件）。
                          // 选区生图浮条：放在最后，才能压在上面两层之上。
                          // 外面再包一层 IgnorePointer 是**双保险**：这一层绝不能
                          // 吃掉正文的鼠标事件（拖动选中靠的就是这些事件）。
                          Positioned.fill(
                            child: IgnorePointer(
                              child: SelectionGenBar(state: state),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NoDoc extends StatelessWidget {
  const _NoDoc();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BrushIcon(Icons.auto_stories_outlined, size: 42, color: T.textFaint),
          const SizedBox(height: 16),
          Text('没有打开的稿件', style: ui(14, color: T.textDim)),
          const SizedBox(height: 6),
          Text('在左侧新建一个章节，或选择已有文件', style: ui(12, color: T.textFaint)),
        ],
      ),
    );
  }
}

/// 稿件栏的「更多」：低频入口收在这里，避免一行塞九个按钮后被裁掉。
class _MoreMenu extends StatelessWidget {
  const _MoreMenu({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final hasProject = state.currentProject != null;
    final hasChapter = state.currentChapterId != null;
    return PopupMenuButton<String>(
      tooltip: '更多：知识库 / 技能包 / 设定 / 体检 / 影响 / 导出',
      position: PopupMenuPosition.under,
      padding: EdgeInsets.zero,
      onSelected: (v) async {
        switch (v) {
          case 'knowledge':
            await showKnowledgeDialog(context, state);
          case 'skills':
            await showSkillsDialog(context, state);
          case 'setup':
            await _openSetup(context, state);
          case 'health':
            await _openHealth(context, state);
          case 'preview':
            await showDocPreview(context, state);
          case 'impact':
            await _openImpact(context, state);
          case 'txt':
            await _exportBook(context, state, 'txt');
          case 'epub':
            await _exportBook(context, state, 'epub');
        }
      },
      itemBuilder: (_) => [
        _item(
          'knowledge',
          Icons.local_library_outlined,
          '知识库',
          enabled: hasProject,
        ),
        _item('skills', Icons.extension_outlined, '技能包', enabled: hasProject),
        const PopupMenuDivider(height: 6),
        // 故事档案 / 改写本章 / 续写规划已下线。
        //
        // 这三件事在会话里让 Agent 直接做更好：它带着上下文、能连着改几章、
        // 中途还能问你要不要调整。做成固定对话框反而是个收窄的入口 ——
        // 选项在表单里写死，用户想改个措辞就只能重来。
        _item('setup', Icons.tune, '设定', enabled: hasChapter),
        _item('preview', Icons.article_outlined, '排版预览', enabled: hasChapter),
        _item(
          'health',
          Icons.monitor_heart_outlined,
          '体检',
          enabled: hasChapter,
        ),
        _item('impact', Icons.call_split, '影响分析', enabled: hasChapter),
        const PopupMenuDivider(height: 6),
        _item('txt', Icons.description_outlined, '导出 TXT', enabled: hasProject),
        _item('epub', Icons.menu_book_outlined, '导出 EPUB', enabled: hasProject),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        child: Row(
          children: [
            const BrushIcon(Icons.more_horiz, size: 15, color: T.textDim),
            const SizedBox(width: 4),
            Text('更多', style: ui(12, color: T.textDim)),
          ],
        ),
      ),
    );
  }

  PopupMenuItem<String> _item(
    String value,
    IconData icon,
    String label, {
    required bool enabled,
  }) {
    return PopupMenuItem<String>(
      value: value,
      height: 36,
      enabled: enabled,
      child: Row(
        children: [
          BrushIcon(icon, size: 14, color: enabled ? T.textDim : T.textFaint),
          const SizedBox(width: 8),
          Text(label, style: ui(11.5, color: enabled ? T.text : T.textFaint)),
        ],
      ),
    );
  }
}

// ---- 稿件栏「更多」里的三个面板 ----
// 之前这三个对话框的渲染代码跟着 _ToolDivider 一起被误删了，
// 这里按状态层已有的数据重写：功能不变，展示更朴素。

Future<void> _openHistory(BuildContext context, AppState state) async {
  await state.loadSnapshots();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: T.surfaceAlt,
      title: Text('历史版本', style: ui(14, weight: FontWeight.w600)),
      content: SizedBox(
        width: 520,
        height: 400,
        child: state.snapshots.isEmpty
            ? Center(
                child: Text('这一章还没有快照', style: ui(11.5, color: T.textFaint)),
              )
            : ListView.builder(
                itemCount: state.snapshots.length,
                itemBuilder: (_, i) {
                  final sn = state.snapshots[i];
                  final stamp = '${sn['stamp'] ?? sn['id'] ?? ''}';
                  final chars = sn['chars'] ?? sn['words'] ?? '';
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(stamp, style: ui(11.5, color: T.textDim)),
                        ),
                        if ('$chars'.isNotEmpty)
                          Text('$chars 字', style: ui(10, color: T.textFaint)),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: () async {
                            final ok = await state.restoreTo(stamp);
                            if (!ctx.mounted) return;
                            Navigator.pop(ctx);
                            state.note(ok ? '已回滚到 $stamp' : '回滚失败');
                          },
                          child: Text('回滚', style: ui(11.5, color: T.accent)),
                        ),
                      ],
                    ),
                  );
                },
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

Future<void> _openHealth(BuildContext context, AppState state) async {
  await state.loadHealth();
  if (!context.mounted) return;
  await _showReport(context, '全书体检', state.healthReport);
}

Future<void> _openImpact(BuildContext context, AppState state) async {
  await state.loadImpact();
  if (!context.mounted) return;
  await _showReport(context, '改动影响', state.impactReport);
}

/// 体检/影响的返回结构一直在变，这里只做「看得懂」的兜底：
/// 数值/字符串逐条列，嵌套结构折成缩进文本。
Future<void> _showReport(
  BuildContext context,
  String title,
  Map<String, dynamic>? data,
) async {
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: T.surfaceAlt,
      title: Text(title, style: ui(14, weight: FontWeight.w600)),
      content: SizedBox(
        width: 560,
        height: 420,
        child: data == null
            ? Center(
                child: Text('没有数据', style: ui(11.5, color: T.textFaint)),
              )
            : SingleChildScrollView(
                child: SelectableText(
                  const JsonEncoder.withIndent('  ').convert(data),
                  style: ui(11, color: T.textDim, height: 1.7),
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

Future<void> _exportBook(
  BuildContext context,
  AppState state,
  String format,
) async {
  try {
    final path = await state.exportBook(format: format);
    if (!context.mounted) return;

    // 手机 / 平板上，引擎把文件写在 app 私有目录 —— 文件管理器里根本看不到。
    // 所以这里把内容交给系统「保存到」，让用户自己挑位置。
    if (Platform.isAndroid || Platform.isIOS) {
      final f = File(path);
      if (!f.existsSync()) {
        state.note('导出失败：文件没写出来');
        return;
      }
      final name = f.path.split(RegExp(r'[/\\]')).last;
      final saved = await saveLocalFile(name, path);
      if (!context.mounted) return;
      state.note(saved == null ? '已取消保存' : '已保存 $name');
      return;
    }

    state.note('已导出 ${path.split(Platform.pathSeparator).last}');
    try {
      await Process.run('explorer.exe', ['/select,', path]);
    } catch (e) {
      agentTrace('warn', 'studio_page 失败：$e');
    }
  } catch (e) {
    if (!context.mounted) return;
    state.note('导出失败：$e');
  }
}

Future<void> _openSetup(BuildContext context, AppState state) async {
  final project = state.currentProject;
  final cid = state.currentChapterId;
  if (project == null || cid == null) return;
  final matches = project.chapters.where((c) => c.id == cid);
  if (matches.isEmpty) return;
  await showDialog<bool>(
    context: context,
    builder: (_) => ChapterSetupDialog(
      state: state,
      project: project,
      chapter: matches.first,
    ),
  );
}
