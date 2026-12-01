import 'dart:async';

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/ink_title.dart';
import '../core/ink_wash.dart';
import '../core/motion.dart';
import '../core/theme.dart';
import 'library_page.dart';
import 'writing_dialogs.dart';
import '../core/ink_icons.dart';

/// 欢迎页：启动先到这里。
///
/// 不堆功能，只回答三个问题：现在几点/该写哪本、上次停在哪、还能做什么。
/// 底色是现画的宣纸 + 远山 + 泼墨（见 ink_wash.dart），不是一张会变形的背景图。
class WelcomePage extends StatelessWidget {
  const WelcomePage({
    super.key,
    required this.state,
    required this.onOpenStudio,
    required this.onOpenLibrary,
    required this.onOpenModels,
    required this.onOpenBlueprint,
  });

  final AppState state;
  final VoidCallback onOpenStudio;
  final VoidCallback onOpenLibrary;
  final VoidCallback onOpenModels;
  final VoidCallback onOpenBlueprint;

  @override
  Widget build(BuildContext context) {
    final projects = state.projects;
    final last = state.currentProject ??
        (projects.isNotEmpty ? projects.first : null);
    final wide = MediaQuery.sizeOf(context).width > 1100;

    return Stack(
      children: [
        // 纸、墨、山：整页铺底，内容压在上面滚
        const Positioned.fill(child: InkBackdrop()),
        SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(40, 40, 40, 48),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1040),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  FadeSlideIn(child: _greeting(last, wide)),
                  const SizedBox(height: 28),
                  FadeSlideIn(
                    delay: const Duration(milliseconds: 60),
                    child: _hero(context, last, wide),
                  ),
                  if (projects.isNotEmpty) ...[
                    const SizedBox(height: 34),
                    FadeSlideIn(
                      delay: const Duration(milliseconds: 120),
                      child: _sectionTitle('最近在写', '${projects.length} 本'),
                    ),
                    const SizedBox(height: 14),
                    _recent(projects.take(3).toList()),
                  ],
                  const SizedBox(height: 34),
                  FadeSlideIn(
                    delay: const Duration(milliseconds: 180),
                    child: _sectionTitle('去哪儿', ''),
                  ),
                  const SizedBox(height: 14),
                  FadeSlideIn(
                    delay: const Duration(milliseconds: 220),
                    child: _shortcuts(context),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ---- 顶部问候 ----

  /// 问候区是唯一会"自己变"的地方（时间段、日期、干支），
  /// 所以它单独拿一个定时器：整页不动，这里到点自动翻。
  Widget _greeting(ProjectInfo? last, bool wide) =>
      _GreetingBlock(last: last, wide: wide);

  // ---- 主卡 ----

  Widget _hero(BuildContext context, ProjectInfo? last, bool wide) {
    return Container(
      padding: const EdgeInsets.fromLTRB(26, 24, 26, 24),
      decoration: BoxDecoration(
        // 主卡是一张"纸"，不是一块面板：暖白底 + 一根发丝边
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFFFFFDFA), Color(0xFFFAF6EC)],
        ),
        borderRadius: BorderRadius.circular(T.panelRadius),
        border: Border.all(color: const Color(0x142A2723)),
        boxShadow: const [
          BoxShadow(color: T.shadow, blurRadius: 18, offset: Offset(0, 6)),
        ],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  last == null ? '从第一页开始' : '接着写',
                  style: ui(10.5, color: T.accent, weight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Text(
                  last?.title ?? '新的一本',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: InkTitle.style(28),
                ),
                if ((last?.premise ?? '').isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(last!.premise,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: ui(11.5, color: T.textDim, height: 1.7)),
                ],
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    _Primary(
                      label: last == null ? '新建长篇' : '继续写作',
                      icon: last == null
                          ? Icons.add
                          : Icons.edit_outlined,
                      onTap: () async {
                        if (last == null) {
                          await showNewProject(context, state,
                              onCreated: onOpenStudio);
                          return;
                        }
                        await state.openProject(last.id);
                        onOpenStudio();
                      },
                    ),
                    _Ghost(
                      label: '导入电子书',
                      icon: Icons.upload_file,
                      onTap: () => showImportDialog(context, state),
                    ),
                    if (last != null)
                      _Ghost(
                        label: '书库',
                        icon: Icons.menu_book_outlined,
                        onTap: onOpenLibrary,
                      ),
                  ],
                ),
              ],
            ),
          ),
          if (wide) ...[
            const SizedBox(width: 20),
            // 右侧：三个数字，比任何插画都有用
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                _stat('${last?.chapters.length ?? 0}', '章'),
                const SizedBox(height: 14),
                _stat(_words(last), '字'),
                const SizedBox(height: 14),
                _stat('${last?.characters.length ?? 0}', '人物'),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _stat(String value, String unit) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(value, style: serif(22, height: 1)),
        const SizedBox(width: 3),
        Text(unit, style: ui(9.5, color: T.textFaint)),
      ],
    );
  }

  // ---- 最近在写 ----

  Widget _recent(List<ProjectInfo> items) {
    return Row(
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Expanded(
            child: FadeSlideIn(
              delay: Duration(milliseconds: 120 + i * 40),
              child: HoverLift(child: _recentCard(items[i])),
            ),
          ),
        ],
        // 只有一本时补两个空位，避免卡片被拉得又宽又扁
        for (var i = items.length; i < 3; i++) ...[
          const SizedBox(width: 12),
          const Expanded(child: SizedBox()),
        ],
      ],
    );
  }

  Widget _recentCard(ProjectInfo p) {
    final active = state.currentProject?.id == p.id;
    return InkWell(
      onTap: () async {
        await state.openProject(p.id);
        onOpenStudio();
      },
      borderRadius: BorderRadius.circular(T.radius),
      child: Container(
        height: 132,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        decoration: BoxDecoration(
          color: T.surface,
          borderRadius: BorderRadius.circular(T.radius),
          border: Border.all(color: active ? T.accent : T.border),
          boxShadow: const [
            BoxShadow(color: T.shadow, blurRadius: 10, offset: Offset(0, 4)),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(p.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: InkTitle.style(16, color: T.text)),
            const SizedBox(height: 6),
            Text(
              '${p.chapters.length} 章 · ${_words(p)} 字',
              style: ui(10, color: T.textFaint),
            ),
            const Spacer(),
            Text(
              p.premise.isEmpty ? '（还没写故事前提）' : p.premise,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ui(10.5, color: T.textDim, height: 1.6),
            ),
          ],
        ),
      ),
    );
  }

  // ---- 快捷入口 ----

  Widget _shortcuts(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _Shortcut(
            icon: Icons.menu_book_outlined,
            title: '书库',
            desc: '所有书，按最近更新排',
            onTap: onOpenLibrary,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _Shortcut(
            icon: Icons.account_tree_outlined,
            title: '蓝图',
            desc: '卷、章、伏笔的整体结构',
            onTap: onOpenBlueprint,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _Shortcut(
            icon: Icons.hub_outlined,
            title: '设置',
            desc: '厂商、密钥、运行档位',
            onTap: onOpenModels,
          ),
        ),
      ],
    );
  }

  Widget _sectionTitle(String title, String trailing) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(title, style: InkTitle.style(15, color: T.textDim)),
        const SizedBox(width: 10),
        // 飞白短横代替 1px 细线：一笔带过，不是 UI 分隔条
        DryBrushLine(width: 64, height: 5, color: T.textFaint, seed: title.length * 7),
        const Spacer(),
        if (trailing.isNotEmpty)
          Text(trailing, style: ui(9.5, color: T.textFaint)),
      ],
    );
  }
}

String _words(ProjectInfo? p) {
  if (p == null) return '0';
  final n = p.chapters.fold<int>(0, (a, c) => a + c.words);
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)} 万';
  return '$n';
}

class _Primary extends StatefulWidget {
  const _Primary({required this.label, required this.icon, required this.onTap});

  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  State<_Primary> createState() => _PrimaryState();
}

class _PrimaryState extends State<_Primary> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: M.fast,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            // 主按钮用墨色，不用朱砂：整页只留印章一处红，红多了就不是水墨了
            color: _hover ? const Color(0xFF3B3630) : const Color(0xFF2A2723),
            borderRadius: BorderRadius.circular(T.radiusSm),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF2A2723).withValues(alpha: 0.20),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Row(
            children: [
              BrushIcon(widget.icon, size: 15, color: T.onAccent),
              const SizedBox(width: 7),
              Text(widget.label,
                  style: ui(12,
                      color: T.onAccent, weight: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );
  }
}

class _Ghost extends StatelessWidget {
  const _Ghost({required this.label, required this.icon, required this.onTap});

  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: onTap,
      icon: BrushIcon(icon, size: 15, color: T.textDim),
      label: Text(label, style: ui(11.5, color: T.textDim)),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        side: const BorderSide(color: T.border),
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(T.radiusSm)),
      ),
    );
  }
}

class _Shortcut extends StatefulWidget {
  const _Shortcut({
    required this.icon,
    required this.title,
    required this.desc,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String desc;
  final VoidCallback onTap;

  @override
  State<_Shortcut> createState() => _ShortcutState();
}

class _ShortcutState extends State<_Shortcut> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: M.fast,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: _hover ? T.surfaceHover : Colors.transparent,
            borderRadius: BorderRadius.circular(T.radius),
            border: Border.all(color: T.inkLine),
          ),
          child: Row(
            children: [
              BrushIcon(widget.icon,
                  size: 18, color: _hover ? T.accent : T.textDim),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(widget.title,
                        style: ui(12, weight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(widget.desc,
                        style: ui(9.5, color: T.textFaint)),
                  ],
                ),
              ),
              BrushIcon(Icons.arrow_forward, size: 13, color: T.textFaint),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 问候区

/// 按小时给问候语。抽成函数是因为定时器和 build 都要用同一份判断。
String greetingOf(DateTime now) {
  final h = now.hour;
  if (h < 5) return '还在写？';
  if (h < 11) return '早上好';
  if (h < 14) return '中午好';
  if (h < 18) return '下午好';
  if (h < 23) return '晚上好';
  return '夜深了';
}

/// 会自己走时的问候区。
///
/// 整页是 StatelessWidget，只在 AppState 变化时重建；而「下午好」和「10 月 29 日」
/// 是跟墙上时钟走的 —— 开着过夜、或者从 13:59 坐到 14:01，它不会自己翻。
/// 所以这一段单独拿一个 20 秒的定时器，只在**文案真的变了**的时候 setState，
/// 其余时间一次重绘都不做。
class _GreetingBlock extends StatefulWidget {
  const _GreetingBlock({required this.last, required this.wide});

  final ProjectInfo? last;
  final bool wide;

  @override
  State<_GreetingBlock> createState() => _GreetingBlockState();
}

class _GreetingBlockState extends State<_GreetingBlock> {
  Timer? _tick;
  String _stamp = '';

  @override
  void initState() {
    super.initState();
    _stamp = _currentStamp();
    _tick = Timer.periodic(const Duration(seconds: 20), (_) {
      final now = _currentStamp();
      if (now != _stamp && mounted) setState(() => _stamp = now);
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// 影响这段文案的所有变量：日期 + 问候语（问候语本身由小时决定）
  String _currentStamp() {
    final n = DateTime.now();
    return '${n.year}-${n.month}-${n.day}-${greetingOf(n)}';
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final hello = greetingOf(now);
    const week = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final last = widget.last;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                // 日期用毛笔字，和标题同一支笔，不是"上面小字下面大字"的排版
                Text('${now.month} 月 ${now.day} 日',
                    style: InkTitle.style(13, color: T.textDim)),
                const SizedBox(width: 8),
                Text(week[now.weekday - 1],
                    style: ui(10, color: T.textFaint)),
              ],
            ),
            InkTitle(hello, size: widget.wide ? 62 : 46),
            const SizedBox(height: 4),
            Text(
              last == null
                  ? '还没有书。新建一本，或者把已有的电子书导进来。'
                  : '上次停在《${last.title}》· ${last.chapters.length} 章 · ${_words(last)} 字',
              style: ui(11.5, color: T.textDim),
            ),
          ],
        ),
        // 落款紧跟着题字（竖排干支季节 + 一方朱文印），不是飘到窗口最右边
        // 不加 const：它内部也读 DateTime.now()，跨日时要跟着重建
        if (widget.wide)
          Padding(
            padding: const EdgeInsets.only(left: 30, bottom: 18),
            child: InkColophon(key: ValueKey(_stamp)),
          ),
        const Spacer(),
      ],
    );
  }
}
