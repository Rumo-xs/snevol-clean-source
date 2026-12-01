import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_state.dart';
import '../core/brand.dart';
import '../core/motion.dart';
import '../core/title_bar.dart';
import 'editor_toolbar.dart';
import 'find_replace_dialog.dart';
import 'welcome_page.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../core/touch.dart';
import 'agent_panel.dart';
import 'project_tabs.dart';
import 'blueprint_page.dart';
import 'library_page.dart';
import 'settings_page.dart';
import 'pet/pet_brain.dart';
import 'pet/pet_view.dart';
import 'studio_page.dart';
import '../core/ink_border.dart';
import '../core/ink_icons.dart';
import '../core/ink_tabs.dart';

/// 导航只留「真有内容」的四块。
/// 知识库 / 技能包已经从导航移走，改成编辑器顶栏的弹框（写这一章时才需要翻）。
/// 一致性 / 改编 / 配音还是空的，占着一格只会让人以为功能坏了 —— 等做出来再加。
enum PageKind { welcome, library, studio, blueprint, settings }

class Shell extends StatefulWidget {
  const Shell({
    super.key,
    required this.state,
    this.onRevive,
    this.initialPage = PageKind.welcome,
    this.windowControls = true,
  });

  /// 安卓平板复用整个桌面外壳时关掉窗口按钮（没有窗口可操作）。
  final bool windowControls;

  final AppState state;

  /// 默认从欢迎页进；测试里直接指定工作室，免得每条用例都先点导航。
  final PageKind initialPage;

  /// 引擎掉线时的一键重启（由根组件提供，内部会重新拉起子进程）。
  final Future<void> Function()? onRevive;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  late PageKind _page = widget.initialPage;

  AppState get s => widget.state;

  /// 桌宠的情绪大脑：挂在 Shell 上，随壳一起生死
  /// 她自己能被拖到哪儿、多大。只活在这个会话里，不落盘 ——
  /// 桌宠的摆位是即时的，重启回到默认位置更符合预期。
  Offset _petShift = Offset.zero;
  double _petScale = 1.0;

  /// 左右两栏的宽度，**可拖**。
  /// 章节列表和 Agent 面板的合适宽度因人而异（长章名 / 长对话），
  /// 写死一个值总有一边难受。只活在本次会话里，不落盘。
  double _libraryW = 248;
  double _agentW = 404;

  /// 她只有一张嘴：气泡里的话来自她自己刚说过的正文（sayFromReply），
  /// 不再由第二个模型另编 —— 那会变成"两个<NICKNAME>在说话"。
  /// 模板池只在没得取的时候兜底（闲置自言自语、她自己的反应）。
  late final PetBrain _pet = PetBrain(s);

  @override
  void initState() {
    super.initState();
    // 引擎推来的桌宠信号，唯一入口在这里：状态层不认识 brain，只管转发。
    // 少了这两行，pet_act / character 事件会静默掉在地上 —— 她的动作和情绪都不会变。
    s.onPetCue = (routine, text) => _pet.playRoutine(routine, text: text);
    s.onCharacter = (mood, line, aff) => _pet.applyCharacter(mood, line, aff);
  }

  @override
  void dispose() {
    // AppState 活得比 Shell 长，回调必须摘掉，否则指向已 dispose 的 brain
    s.onPetCue = null;
    s.onCharacter = null;
    _pet.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showAgent = _page == PageKind.studio;

    // 安卓的返回键：在别的页面按一下回工作室，在工作室按才退出。
    // 桌面上 PopScope 不影响任何东西（没有系统返回手势）。
    return PopScope(
      canPop: !Touch.on || _page == PageKind.studio,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        setState(() => _page = PageKind.studio);
      },
      child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            showFindReplace(context, s),
        const SingleActivator(LogicalKeyboardKey.keyB, control: true): () =>
            s.wrapSelection('**', '**'),
        const SingleActivator(LogicalKeyboardKey.keyI, control: true): () =>
            s.wrapSelection('*', '*'),
        const SingleActivator(LogicalKeyboardKey.keyI,
            control: true, shift: true): () =>
            _indentWithToast(context, s),
      },
      child: Scaffold(
      // 桌面色：板与板之间露出的缝
      backgroundColor: T.chrome,
      body: Column(
        children: [
          AppTitleBar(
            state: s,
            onRevive: widget.onRevive,
            windowControls: widget.windowControls,
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                  T.gutter, 6, T.gutter, T.gutter),
              child: Column(
                children: [
                  // 先一排项目标签，再是四块板子。
                  // 顶部原来紧贴标题栏（padding 是 0），一进来就有种"被压扁"的感觉；
                  // 空出 6 + 标签栏本身的高度，视线才有落点。
                  ProjectTabs(state: s),
                  const SizedBox(height: 6),
            Expanded(
              child: LayoutBuilder(builder: (context, box) {
                // 四块板 + 三道缝，再窄就把书库栏收掉
                final narrow = box.maxWidth < 1000;
                // 会话里要挂一条「用户消息索引」，比原来宽一点才有位置。
                // 用户拖过就以拖动值为准，但永远给正文留出至少 420。
                // 窄屏（<1240）时默认 340，宽屏 404 —— 拖动之后不再回弹。
                final panelW = _agentW.clamp(
                    300.0, (box.maxWidth - 420).clamp(300.0, 700.0));
                final showLibrary = _page == PageKind.studio && !narrow;
                return Row(
                  // 四块板子一律撑满高度。交给子项自己撑的话，导航栏那块
                  // 会按内在高度收缩（它内部是 Column + Expanded，算不出内在高度），
                  // 结果整个侧栏被压成一条、溢出报错。
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _Pane(
                      width: 76,
                      child: _NavRail(
                        current: _page,
                        onSelect: (p) => setState(() => _page = p),
                      ),
                    ),
                    const SizedBox(width: T.gutter),
                    if (showLibrary) ...[
                      _Pane(
                          width: _libraryW, child: _LibraryPane(state: s)),
                      _Resizer(
                        onDrag: (dx) => setState(() => _libraryW =
                            (_libraryW + dx).clamp(190.0, 420.0)),
                      ),
                    ],
                    Expanded(
                      child: Stack(
                        children: [
                          Positioned.fill(
                            right: showAgent ? panelW + T.gutter : 0,
                            child: _Pane(
                              child: AnimatedSwitcher(
                                duration: M.base,
                                switchInCurve: M.curve,
                                switchOutCurve: M.curve,
                                layoutBuilder: (current, previous) => Stack(
                                  fit: StackFit.expand,
                                  alignment: Alignment.topLeft,
                                  children: [...previous, ?current],
                                ),
                                transitionBuilder: (child, anim) => FadeTransition(
                                  opacity: anim,
                                  child: SlideTransition(
                                    position: Tween<Offset>(
                                      begin: const Offset(0, 0.008),
                                      end: Offset.zero,
                                    ).animate(anim),
                                    child: child,
                                  ),
                                ),
                                child: KeyedSubtree(
                                    key: ValueKey(_page), child: _body()),
                              ),
                            ),
                          ),
                          // Agent 面板的左边界：拖动改它的宽度。
                          // 手柄压在缝上（6px），hover 才显色 —— 平时看不见，
                          // 但鼠标移过去就知道这里能动。
                          if (showAgent)
                            Positioned(
                              top: 0,
                              bottom: 0,
                              right: panelW + 1,
                              width: 7,
                              child: _Resizer(
                                onDrag: (dx) => setState(() => _agentW =
                                    (_agentW - dx).clamp(300.0, 700.0)),
                              ),
                            ),
                          // 面板**始终留在树上**，只在离开写作台时 Offstage。
                          // 直接 `if (showAgent)` 会把它整棵摘掉：State 销毁、滚动位置丢失、
                          // 正在跑的卡片重建一遍 —— 切页面回来像"任务没了"就是这条路。
                          // Offstage 不 layout / 不绘制 / 不命中，但保住 Element 与 State。
                          if (s.currentProject != null)
                            Positioned(
                              top: 0,
                              bottom: 0,
                              right: 0,
                              width: panelW,
                              child: Offstage(
                                offstage: !showAgent,
                                child: _Pane(
                                  child: AgentPanel(
                                      state: s,
                                      key: const ValueKey('agent-panel')),
                                ),
                              ),
                            ),
                          // 桌宠只在写作台出现：她是陪你写字的，不是全局装饰。
                          // 必须让开 agent 面板的宽度 —— 否则她会盖住输入框的发送按钮。
                          //
                          // 配音页签下收起：那一屏是"读一份清单"（角色 / 段落 / 时长），
                          // 被立绘压住就没法核对了。她的状态还在，切回正文就回来。
                          if (_page == PageKind.studio && !s.audioTab)
                            Positioned(
                              right: (showAgent ? panelW + T.gutter + 10 : 10)
                                  - _petShift.dx,
                              bottom: 6 - _petShift.dy,
                              width: 128 * _petScale,
                              height: 272 * _petScale,
                              child: PetView(
                                brain: _pet,
                                height: 236 * _petScale,
                                key: const ValueKey('pet-view'),
                                // 她自己不知道摆在哪儿，只知道自己偏了多少 ——
                                // 靠这个决定下一步该往哪边迈
                                shiftX: _petShift.dx,
                                onDrag: (d) => setState(() {
                                  // 夹在窗口里：不让她被拖出去找不回来
                                  _petShift = Offset(
                                    (_petShift.dx + d.dx).clamp(-1600.0, 1600.0),
                                    (_petShift.dy + d.dy).clamp(-900.0, 900.0),
                                  );
                                }),
                                // 走完一段把净位移交回来：位置真的改了，不是只播一段动画。
                                // 她不"知道"自己在哪，所以这里不用再夹一次 —— 方向决策
                                // 已经保证走两段就折返，拖拽的 ±1600 也够住。
                                onTravel: (dx) => setState(() {
                                  _petShift = Offset(
                                    (_petShift.dx + dx).clamp(-1600.0, 1600.0),
                                    _petShift.dy,
                                  );
                                }),
                                onScale: (f) => setState(() {
                                  _petScale = (_petScale * f).clamp(0.55, 1.7);
                                }),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                );
              }),
            ),
                  // 配音页签下收起文字工具栏：那一栏全是格式与正文操作，
                  // 配音台自己有播放控制，两套并排会互相抢
                  if (_page == PageKind.studio && !s.audioTab) ...[
                    const SizedBox(height: T.gutter),
                    _Pane(
                      height: 44,
                      radius: 12,
                      child: EditorToolbar(state: s),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
      ),
      ),
    );
  }

  void _indentWithToast(BuildContext context, AppState s) {
    final n = s.indentCurrent();
    s.note(n == 0 ? '已经是缩进状态' : '缩进了 $n 段');
  }

  Widget _body() {
    switch (_page) {
      case PageKind.welcome:
        return WelcomePage(
          state: s,
          onOpenStudio: () => setState(() => _page = PageKind.studio),
          onOpenLibrary: () => setState(() => _page = PageKind.library),
          onOpenBlueprint: () => setState(() => _page = PageKind.blueprint),
          onOpenModels: () => setState(() => _page = PageKind.settings),
        );
      case PageKind.library:
        return LibraryPage(
          state: s,
          onOpenStudio: () => setState(() => _page = PageKind.studio),
        );
      case PageKind.studio:
        return StudioPage(state: s);
      case PageKind.blueprint:
        return BlueprintPage(state: s);
      case PageKind.settings:
        return SettingsPage(state: s);
    }
  }
}

class _NavRail extends StatelessWidget {
  const _NavRail({required this.current, required this.onSelect});

  final PageKind current;
  final ValueChanged<PageKind> onSelect;

  static const _items = <(PageKind, IconData, String)>[
    (PageKind.welcome, Icons.wb_twilight, '欢迎'),
    (PageKind.library, Icons.menu_book_outlined, '书库'),
    (PageKind.studio, Icons.edit_outlined, '写作'),
    (PageKind.blueprint, Icons.account_tree_outlined, '蓝图'),
    (PageKind.settings, Icons.settings_outlined, '设置'),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      color: T.chrome,
      child: Column(
        children: [
          const SizedBox(height: 14),
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              // 平涂朱砂，不做渐变：渐变方块一眼就是"web 应用图标"，
              // 平涂更接近印泥盖在纸上的效果
              color: T.accent,
              borderRadius: BorderRadius.circular(6),
            ),
            // 朱文印：「暖」这一个字就是整个标志
            child: const Text(
              Brand.seal,
              style: TextStyle(
                fontFamily: 'MaShanZheng',
                fontFamilyFallback: ['KaiTi', '楷体', 'SimSun'],
                fontSize: 23,
                height: 1.0,
                color: T.onAccent,
              ),
            ),
          ),
          const SizedBox(height: 18),
          // 10 个入口在小窗口放不下。必须可滚，否则最下面两个（模型/设置）
          // 会被裁掉 —— 用户看到的不是「没做」，而是「点不到」。
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              // 给一个确定高度：滚动区里的子项必须有内在高度，
              // 否则外层 Column 的 Expanded 在宽松约束下算不出高度，会把导航挤成一条。
              child: SizedBox(
                height: _items.length * _RailItem.height + 10,
                // 整套入口共用**一个**版框，格子之间用界行分栏 ——
                // 每格单独套框会变成五个互不相干的方盒子，整体关系就没了。
                child: ClassicGroup(
                  count: _items.length,
                  itemExtent: _RailItem.height,
                  seed: 17,
                  child: Column(
                    children: [
                      for (final (kind, icon, label) in _items)
                        _RailItem(
                          icon: icon,
                          label: label,
                          active: current == kind,
                          onTap: () => onSelect(kind),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _RailItem extends StatefulWidget {
  const _RailItem({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  /// 每格高度。界行的位置按它算，所以 `ClassicGroup.itemExtent` 必须用同一个值。
  static const double height = 54;

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  State<_RailItem> createState() => _RailItemState();
}

class _RailItemState extends State<_RailItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.active;
    return Tooltip(
      message: widget.label,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: SizedBox(
            height: _RailItem.height,
            child: Stack(
              children: [
                // 选中：一层很淡的墨，像纸被手指摩挲过
                Positioned.fill(
                  child: AnimatedContainer(
                    duration: M.fast,
                    color: active
                        ? const Color(0x122A2723)
                        : (_hover ? const Color(0x082A2723) : Colors.transparent),
                  ),
                ),
                // 书耳：贴着内框左缘的一小段朱砂线。古籍在书耳上写书名，
                // 这里只留一道记号，红不外扩。
                if (active)
                  Positioned(
                    left: 0,
                    top: _RailItem.height * 0.24,
                    bottom: _RailItem.height * 0.24,
                    child: Container(
                      width: 2,
                      decoration: BoxDecoration(
                        color: T.accent,
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                  ),
                Center(
                  child: TweenAnimationBuilder<Color?>(
                    tween: ColorTween(
                      end: active ? T.text : (_hover ? T.textDim : T.textFaint),
                    ),
                    duration: M.fast,
                    builder: (_, color, _) =>
                        BrushIcon(widget.icon, size: 21, color: color),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LibraryPane extends StatefulWidget {
  const _LibraryPane({required this.state});

  final AppState state;

  @override
  State<_LibraryPane> createState() => _LibraryPaneState();
}

class _LibraryPaneState extends State<_LibraryPane> {
  String _filter = '';
  final _newTitle = TextEditingController();

  // 以前没有 dispose：每重建一次书库面板就漏一个 controller（还有它的
  // 焦点节点和 value notifier）。这类泄漏不会立刻报错，只是越用越沉。
  @override
  void dispose() {
    _newTitle.dispose();
    super.dispose();
  }

  AppState get s => widget.state;

  Future<void> _addChapter() async {
    final name = _newTitle.text.trim();
    if (name.isEmpty) return;
    try {
      await s.addChapter(name);
      _newTitle.clear();
      if (mounted) setState(() {});
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final project = s.currentProject;
    return Container(
      color: T.surface,
      child: project == null ? _noProject() : _chapters(project),
    );
  }

  Widget _noProject() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const BrushIcon(Icons.menu_book_outlined, size: 26, color: T.textFaint),
            const SizedBox(height: 12),
            Text('未选择长篇', style: ui(12.5, color: T.textDim)),
            const SizedBox(height: 6),
            Text('到「书库」新建或打开一本',
                textAlign: TextAlign.center, style: ui(11, color: T.textFaint)),
          ],
        ),
      ),
    );
  }

  Widget _chapters(ProjectInfo p) {
    final chapters = p.chapters
        .where((c) =>
            _filter.isEmpty || c.display.toLowerCase().contains(_filter.toLowerCase()))
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 12, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(p.title,
                    style: ui(13, weight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis),
              ),
              Text('${p.chapters.length} 章', style: ui(10, color: T.textFaint)),
            ],
          ),
        ),
        if (p.premise.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 12, 8),
            child: Text(p.premise,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ui(10.5, color: T.textFaint, height: 1.6)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
          child: TextField(
            onChanged: (v) => setState(() => _filter = v),
            style: ui(12),
            decoration: const InputDecoration(
              hintText: '筛选章节',
              prefixIcon: BrushIcon(Icons.search, size: 15, color: T.textFaint),
              prefixIconConstraints: BoxConstraints(minWidth: 34),
              contentPadding: EdgeInsets.symmetric(vertical: 7),
            ),
          ),
        ),
        Expanded(
          child: chapters.isEmpty
              ? Center(child: Text('还没有章节', style: ui(11.5, color: T.textFaint)))
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  itemCount: chapters.length,
                  itemBuilder: (_, i) => _ChapterTile(
                    chapter: chapters[i],
                    selected: chapters[i].id == s.currentChapterId,
                    onTap: () => s.openChapter(chapters[i].id),
                    onDelete: () => _confirmDeleteChapter(context, s, chapters[i]),
                  ),
                ),
        ),
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          decoration: const BoxDecoration(
            border: Border(top: BorderSide(color: T.border)),
          ),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _newTitle,
                  style: ui(12),
                  onSubmitted: (_) => _addChapter(),
                  decoration: const InputDecoration(
                    hintText: '新章节标题',
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(horizontal: 9, vertical: 8),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              InkWell(
                onTap: _addChapter,
                borderRadius: BorderRadius.circular(5),
                child: const Padding(
                  padding: EdgeInsets.all(5),
                  child: BrushIcon(Icons.add, size: 17, color: T.accent),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

Future<void> _confirmDeleteChapter(
    BuildContext context, AppState s, ChapterInfo c) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: T.surfaceAlt,
      title: Text('删除《${c.display}》？', style: ui(14, weight: FontWeight.w600)),
      content: Text('正文文件会一起删掉，不可撤销。',
          style: ui(11.5, color: T.textDim, height: 1.7)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text('删除', style: ui(12, color: T.red)),
        ),
      ],
    ),
  );
  if (ok != true) return;
  try {
    await s.deleteChapter(c.id);
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('删除失败：$e', style: ui(12))),
    );
  }
}

class _ChapterTile extends StatefulWidget {
  const _ChapterTile({
    required this.chapter,
    required this.selected,
    required this.onTap,
    required this.onDelete,
  });

  final ChapterInfo chapter;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_ChapterTile> createState() => _ChapterTileState();
}

class _ChapterTileState extends State<_ChapterTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final sel = widget.selected;
    final c = widget.chapter;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
          margin: const EdgeInsets.only(bottom: 1),
          decoration: BoxDecoration(
            color: sel ? T.inkSoft : (_hover ? T.surfaceHover : Colors.transparent),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  BrushIcon(Icons.article_outlined, size: 13,
                      color: sel ? T.accent : T.textFaint),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(c.display,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(12.5,
                            color: sel ? T.text : T.textDim,
                            weight: sel ? FontWeight.w600 : FontWeight.w400)),
                  ),
                  Text('${c.words}', style: ui(9.5, color: T.textFaint)),
                  if (_hover)
                    Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: InkWell(
                        onTap: widget.onDelete,
                        borderRadius: BorderRadius.circular(3),
                        child: const Padding(
                          padding: EdgeInsets.all(2),
                          child: BrushIcon(Icons.delete_outline,
                              size: 12, color: T.textFaint),
                        ),
                      ),
                    ),
                ],
              ),
              if (c.summary.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 20, top: 2),
                  child: Text(c.summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(9.5, color: T.textFaint)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Pane extends StatelessWidget {
  const _Pane({
    required this.child,
    this.width,
    this.height,
    this.radius = T.panelRadius,
  });

  final Widget child;
  final double? width;
  final double? height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: _RailItem.height,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(radius),
        boxShadow: const [
          BoxShadow(color: T.shadow, blurRadius: 14, offset: Offset(0, 4)),
        ],
      ),
      // 四块板子的边都是毛边的：Material 的直角灰框一眼是"网页控件"
      child: CustomPaint(
        painter: _PaneBorder(radius: radius),
        child: child,
      ),
    );
  }
}

class _PaneBorder extends CustomPainter {
  const _PaneBorder({required this.radius});

  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      roughRoundRect((Offset.zero & size).deflate(0.5), radius, 1.1, 17),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = T.inkLine,
    );
  }

  @override
  bool shouldRepaint(covariant _PaneBorder old) => old.radius != radius;
}

/// 竖缝上的拖动条：调左右两栏的宽度。
///
/// 平时是一条看不见的透明缝，鼠标移上去才显出一道细线 ——
/// 常显的粗把手会跟 `T.gutter` 的留白打架，界面立刻变"工具箱"。
class _Resizer extends StatefulWidget {
  const _Resizer({required this.onDrag});

  /// 水平位移（像素）。调用方自己决定是加还是减。
  final void Function(double dx) onDrag;

  @override
  State<_Resizer> createState() => _ResizerState();
}

class _ResizerState extends State<_Resizer> {
  bool _hot = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _hot = true),
      onExit: (_) => setState(() => _hot = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
        child: SizedBox(
          width: 7,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: _hot ? 3 : 1,
              height: double.infinity,
              color:
                  _hot ? T.accent.withValues(alpha: 0.45) : Colors.transparent,
            ),
          ),
        ),
      ),
    );
  }
}
