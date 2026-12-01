import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show DeviceOrientation, SystemChrome;

import '../core/app_state.dart';
import '../core/theme.dart';
import 'bible_view.dart';
import 'knowledge_view.dart';
import 'library_view.dart';
import 'reader_view.dart';
import 'settings_view.dart';
import 'skills_view.dart';

/// 一级入口。手机底栏最多 5 个，所以「设定」只在平板的侧轨上出现，
/// 手机上从写作页右上角进（设定是"这本书的附属"）。
enum _Tab { library, write, bible, knowledge, skills, settings }

const _phoneTabs = [_Tab.library, _Tab.write, _Tab.knowledge, _Tab.skills, _Tab.settings];
const _padTabs = [
  _Tab.library,
  _Tab.write,
  _Tab.bible,
  _Tab.knowledge,
  _Tab.skills,
  _Tab.settings,
];

IconData _iconOf(_Tab t, {required bool selected}) => switch (t) {
      _Tab.library =>
        selected ? Icons.menu_book : Icons.menu_book_outlined,
      _Tab.write => selected ? Icons.edit : Icons.edit_outlined,
      _Tab.bible => selected ? Icons.people : Icons.people_outline,
      _Tab.knowledge =>
        selected ? Icons.library_books : Icons.library_books_outlined,
      _Tab.skills => selected ? Icons.extension : Icons.extension_outlined,
      _Tab.settings => selected ? Icons.tune : Icons.tune_outlined,
    };

String _labelOf(_Tab t) => switch (t) {
      _Tab.library => '书架',
      _Tab.write => '写作',
      _Tab.bible => '设定',
      _Tab.knowledge => '知识',
      _Tab.skills => '技能',
      _Tab.settings => '设置',
    };

/// 移动端外壳：**手机用底栏，平板用侧轨**。
///
/// 依据设计笔记第 1 条：桌面端那条宽侧栏在手机上放不下，只有两条路 ——
/// 压成底部标签栏，或升级成完整首页。这个 App 的一级入口只有 4 个
/// （书架 / 写作 / 设定 / 设置），所以手机走底栏；平板横向空间够，
/// 用 NavigationRail 把同一批入口竖过来，把宽度留给正文。
class MobileShell extends StatefulWidget {
  const MobileShell({
    super.key,
    required this.state,
    required this.onRevive,
  });

  final AppState state;
  final Future<void> Function() onRevive;

  /// 平板断点。600 是 Material 的 tablet 起点，但两栏布局至少要 720 才不挤。
  static const double tabletWidth = 720;

  static bool isTablet(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= tabletWidth;

  @override
  State<MobileShell> createState() => _MobileShellState();
}

class _MobileShellState extends State<MobileShell> {
  _Tab _tab = _Tab.library;

  /// 上一次生效的方向策略（true = 平板）。只在尺寸类变化时调一次，
  /// 不要每帧都调 SystemChrome —— 那是跨平台通道。
  static bool? _tabletOrientation;

  /// 手机锁竖屏：写作类应用横过来只会把内容压成一条。
  /// 平板保持可旋转：双栏在横屏才好用。
  void _applyOrientation(bool tablet) {
    if (_tabletOrientation == tablet) return;
    _tabletOrientation = tablet;
    SystemChrome.setPreferredOrientations(tablet
        ? const [
            DeviceOrientation.portraitUp,
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]
        : const [DeviceOrientation.portraitUp]);
  }

  void _go(_Tab t) => setState(() => _tab = t);

  @override
  Widget build(BuildContext context) {
    final tablet = MobileShell.isTablet(context);
    _applyOrientation(tablet);
    final tabs = tablet ? _padTabs : _phoneTabs;
    // 四个页签共享同一个 AppState，任何一页的数据变化（换书、存章、模型切换）
    // 都要能反映到其它页；所以在这一层统一监听，避免每个页面各订阅一次。
    final body = AnimatedBuilder(
      animation: widget.state,
      builder: (context, _) => IndexedStack(
        index: _tab.index,
        children: [
          LibraryView(
            state: widget.state,
            onOpenBook: () => setState(() => _tab = _Tab.write),
          ),
          ReaderView(state: widget.state),
          BibleView(state: widget.state),
          KnowledgeView(state: widget.state),
          SkillsView(state: widget.state),
          SettingsView(state: widget.state),
        ],
      ),
    );

    if (tablet) {
      return Scaffold(
        backgroundColor: T.bg,
        body: SafeArea(
          top: true,
          bottom: true,
          child: Row(
            children: [
              _rail(tabs),
              const VerticalDivider(width: 1, color: T.border),
              Expanded(child: body),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: T.bg,
      body: body,
      bottomNavigationBar: _bar(tabs),
    );
  }

  Widget _rail(List<_Tab> tabs) {
    return NavigationRail(
      selectedIndex: tabs.indexOf(_tab),
      onDestinationSelected: (i) => _go(tabs[i]),
      backgroundColor: T.chrome,
      labelType: NavigationRailLabelType.all,
      indicatorColor: T.accentSoft,
      selectedIconTheme: const IconThemeData(color: T.accent, size: 24),
      unselectedIconTheme: const IconThemeData(color: T.textDim, size: 24),
      selectedLabelTextStyle: ui(13, weight: FontWeight.w600, color: T.accent),
      unselectedLabelTextStyle: ui(13, color: T.textDim),
      minWidth: 96,
      destinations: [
        for (final t in tabs)
          NavigationRailDestination(
            icon: Icon(_iconOf(t, selected: false)),
            selectedIcon: Icon(_iconOf(t, selected: true)),
            label: Text(_labelOf(t)),
          ),
      ],
    );
  }

  /// 底部一级入口。
  ///
  /// 做成**悬浮圆角 Dock** 而不是贴底的整条 NavigationBar：
  /// 贴底那条会把屏幕切成两半（上面内容、下面色块），而且 Material 的
  /// 选中胶囊又厚又钝，跟这套水墨风完全不搭。
  /// 现在是一条半透明的纸片浮在底部，选中项用朱砂淡底托住。
  Widget _bar(List<_Tab> tabs) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(14, 0, 14, bottom > 0 ? bottom + 4 : 10),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            height: 62,
            decoration: BoxDecoration(
              // 米白半透明，不是纯白 —— 玻璃要透出一点纸的颜色
              color: T.bg.withValues(alpha: 0.84),
              borderRadius: BorderRadius.circular(26),
              border: Border.all(color: T.inkLine.withValues(alpha: 0.55)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.07),
                  blurRadius: 20,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Row(
              children: [
                for (final t in tabs) Expanded(child: _dockItem(t)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _dockItem(_Tab t) {
    final on = t == _tab;
    return InkWell(
      onTap: () => _go(t),
      borderRadius: BorderRadius.circular(18),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
        margin: const EdgeInsets.symmetric(vertical: 7, horizontal: 5),
        decoration: BoxDecoration(
          color: on ? T.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(_iconOf(t, selected: on),
                size: 21, color: on ? T.accent : T.textFaint),
            const SizedBox(height: 3),
            Text(_labelOf(t),
                style: ui(10.5,
                    color: on ? T.accent : T.textFaint,
                    weight: on ? FontWeight.w600 : FontWeight.w400)),
          ],
        ),
      ),
    );
  }
}
