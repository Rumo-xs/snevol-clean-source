import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'ai_sheet.dart';
import 'bible_view.dart';
import 'm_ui.dart';
import 'mobile_shell.dart';

/// 写作页。
///
/// 手机：一页只列章节；点一章进全屏编辑器（**进入详情隐藏底栏**，
/// 这是设计笔记第 6 条说的"操作随上下文显隐"）。
/// 平板：左边章节、右边正文，同一页两栏 —— 横向空间够，不必来回跳。
class ReaderView extends StatelessWidget {
  const ReaderView({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final book = state.currentProject;
    if (book == null) {
      return MPage(
        title: '写作',
        child: MEmpty(
          icon: Icons.edit_note,
          title: '还没有打开的书',
          body: '先去「书架」挑一本。\n写正文、看章节计划，都在这里。',
        ),
      );
    }
    return MobileShell.isTablet(context) ? _TabletReader(state: state, book: book) : _PhoneReader(state: state, book: book);
  }
}

class _PhoneReader extends StatelessWidget {
  const _PhoneReader({required this.state, required this.book});

  final AppState state;
  final ProjectInfo book;

  @override
  Widget build(BuildContext context) {
    return MPage(
      title: '写作',
      subtitle: '${book.title} · ${book.chapters.length} 章 · ${book.totalWords} 字',
      headerTrailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 底栏只有 5 个位置，设定属于"这本书的附属"，从这里进
          IconButton(
            tooltip: '设定',
            icon: const Icon(Icons.people_outline, size: 22, color: T.textDim),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => BiblePage(state: state),
            )),
          ),
          IconButton(
            tooltip: '新建一章',
            icon: const Icon(Icons.add, size: 24, color: T.textDim),
            onPressed: () => _addChapter(context),
          ),
        ],
      ),
      child: _ChapterList(
        state: state,
        book: book,
        onPick: (ch) async {
          await state.openChapter(ch.id);
          if (!context.mounted) return;
          await Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => MobileEditorPage(state: state),
          ));
        },
      ),
    );
  }

  Future<void> _addChapter(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _NewChapterDialog(state: state),
    );
    // 对话框自己调用 state.addChapter；这里不需要回传值
  }
}

class _TabletReader extends StatelessWidget {
  const _TabletReader({required this.state, required this.book});

  final AppState state;
  final ProjectInfo book;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: T.bg,
      body: SafeArea(
        top: true,
        bottom: true,
        child: Row(
          children: [
            SizedBox(
              width: 320,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(M.pad, 12, 8, 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('写作', style: mTitle()),
                              const SizedBox(height: 2),
                              Text(
                                '${book.title} · ${book.chapters.length} 章 · ${book.totalWords} 字',
                                style: mCaption(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: '新建一章',
                          icon: const Icon(Icons.add, size: 24, color: T.textDim),
                          onPressed: () => showDialog<void>(
                            context: context,
                            builder: (_) => _NewChapterDialog(state: state),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: _ChapterList(
                      state: state,
                      book: book,
                      selected: state.currentChapterId,
                      onPick: (ch) => state.openChapter(ch.id),
                    ),
                  ),
                ],
              ),
            ),
            const VerticalDivider(width: 1, color: T.border),
            Expanded(
              child: state.currentChapterId == null
                  ? MEmpty(
                      icon: Icons.article_outlined,
                      title: '选一章开始写',
                      body: '左边是这本书的章节。\n选中一章，正文会出现在这里。',
                    )
                  : MobileEditor(state: state, showBack: false),
            ),
            // 够宽（≥1100dp）时把 AI 常驻成第三栏 —— 这就是 PC 的三栏。
            // 不用"点开弹层"的方式：大屏上反复开关反而慢。
            if (MediaQuery.sizeOf(context).width >= 1100) ...[
              const VerticalDivider(width: 1, color: T.border),
              SizedBox(
                width: 360,
                child: MobileAiPanel(state: state),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ChapterList extends StatelessWidget {
  const _ChapterList({
    required this.state,
    required this.book,
    required this.onPick,
    this.selected,
  });

  final AppState state;
  final ProjectInfo book;
  final void Function(ChapterInfo) onPick;
  final String? selected;

  @override
  Widget build(BuildContext context) {
    if (book.chapters.isEmpty) {
      return MEmpty(
        icon: Icons.note_add_outlined,
        title: '还没有章节',
        body: '一本书从第一章开始。\n建章之后可以直接在手机上写正文。',
        primaryLabel: '新建第一章',
        onPrimary: () => showDialog<void>(
          context: context,
          builder: (_) => _NewChapterDialog(state: state),
        ),
      );
    }
    final chapters = book.chapters;
    return ListView.separated(
      padding: const EdgeInsets.only(top: 4, bottom: 96),
      itemCount: chapters.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final ch = chapters[i];
        final active = selected == ch.id;
        return MCard(
          highlight: active,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          onTap: () => onPick(ch),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 34,
                child: Text('${ch.order}',
                    style: ui(15, color: T.textFaint, weight: FontWeight.w600)),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(ch.display,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(17, weight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    Text(
                      ch.summary.isEmpty
                          ? '${ch.words} 字 · 还没写'
                          : '${ch.words} 字 · ${ch.summary}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: mCaption(),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, size: 18, color: T.textFaint),
            ],
          ),
        );
      },
    );
  }
}

/// 手机上的全屏编辑器。独立路由 = 不占底栏，专心写字。
/// 手机上把设定当成独立页面推进来。
class BiblePage extends StatelessWidget {
  const BiblePage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return BibleView(state: state, onBack: () => Navigator.of(context).maybePop());
  }
}

class MobileEditorPage extends StatelessWidget {
  const MobileEditorPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: T.paper,
      body: SafeArea(
        top: true,
        bottom: true,
        child: MobileEditor(state: state, showBack: true),
      ),
    );
  }
}

class MobileEditor extends StatefulWidget {
  const MobileEditor({super.key, required this.state, required this.showBack});

  final AppState state;
  final bool showBack;

  @override
  State<MobileEditor> createState() => _MobileEditorState();
}

class _MobileEditorState extends State<MobileEditor> {
  late final VoidCallback _dirtyWatcher;

  @override
  void initState() {
    super.initState();
    // 桌面端由输入框的 onChanged 标脏；移动端统一在这里挂一次监听，
    // 免得每个输入框各写一遍、漏一个就永远显示"已保存"。
    _dirtyWatcher = () => widget.state.markDirty();
    widget.state.editor.addListener(_dirtyWatcher);
  }

  @override
  void dispose() {
    widget.state.editor.removeListener(_dirtyWatcher);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final ch = state.currentProject?.chapters
        .where((c) => c.id == state.currentChapterId)
        .firstOrNull;
    final chars = state.editor.text.replaceAll(RegExp(r'\s'), '').length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶栏：返回 / 章名 / 保存状态 / 保存
        Container(
          padding: EdgeInsets.fromLTRB(widget.showBack ? 4 : 16, 4, 8, 4),
          decoration: const BoxDecoration(
            color: T.paper,
            border: Border(bottom: BorderSide(color: T.border)),
          ),
          child: Row(
            children: [
              if (widget.showBack)
                IconButton(
                  icon: const Icon(Icons.arrow_back, size: 22),
                  tooltip: '返回章节',
                  onPressed: () async {
                    if (state.dirty) await state.saveCurrent();
                    if (context.mounted) Navigator.of(context).pop();
                  },
                ),
              Expanded(
                child: Text(
                  ch?.display ?? '未选择章节',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(16, weight: FontWeight.w600),
                ),
              ),
              Text('$chars 字', style: ui(13, color: T.textFaint)),
              const SizedBox(width: 4),
              // AI 入口：写作时最常用的动作，放在正文顶栏而不是藏进菜单
              TextButton.icon(
                onPressed: () => showMobileAi(context, state),
                icon: const Icon(Icons.auto_awesome, size: 16, color: T.accent),
                label: Text('AI',
                    style: ui(13.5, color: T.accent, weight: FontWeight.w600)),
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              const SizedBox(width: 2),
              if (state.savingChapter)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                TextButton(
                  onPressed: state.dirty ? () => state.saveCurrent() : null,
                  child: Text(
                    state.dirty ? '保存' : '已保存',
                    style: ui(14,
                        color: state.dirty ? T.accent : T.textFaint,
                        weight: FontWeight.w600),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
            child: TextField(
              controller: state.editor,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              keyboardType: TextInputType.multiline,
              // 正文 18 / 行高 1.85：手机上比桌面更大，缩字号是最常见的错
              style: ui(18, height: 1.85),
              // 用 collapsed 而不是 InputDecoration(border: none)：
              // 主题给输入框留了外框与内边距，正文区会缩成"框里的一段"，
              // 真机截图上一眼就能看到那个多余的方框。
              decoration: const InputDecoration.collapsed(
                hintText: '从这里开始写……',
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _NewChapterDialog extends StatefulWidget {
  const _NewChapterDialog({required this.state});

  final AppState state;

  @override
  State<_NewChapterDialog> createState() => _NewChapterDialogState();
}

class _NewChapterDialogState extends State<_NewChapterDialog> {
  final _title = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: T.surfaceAlt,
      title: Text('新建章节', style: mSubtitle()),
      content: TextField(
        controller: _title,
        autofocus: true,
        style: ui(16),
        decoration: const InputDecoration(
          labelText: '章名',
          hintText: '例：少一页',
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text('取消', style: ui(15, color: T.textDim)),
        ),
        TextButton(
          onPressed: _busy
              ? null
              : () async {
                  final name = _title.text.trim();
                  if (name.isEmpty) return;
                  setState(() => _busy = true);
                  try {
                    await widget.state.addChapter(name);
                    if (context.mounted) Navigator.pop(context);
                  } catch (e) {
                    if (!mounted) return;
                    setState(() => _busy = false);
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text('建章失败：$e')));
                  }
                },
          child: Text('创建', style: ui(15, color: T.accent)),
        ),
      ],
    );
  }
}
