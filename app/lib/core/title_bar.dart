import 'package:flutter/material.dart';

import 'app_state.dart';
import 'brand.dart';
import 'theme.dart';
import 'window_chrome.dart';
import 'ink_icons.dart';

/// 自绘标题栏。
///
/// 系统的标题栏已经被 runner 里的 WM_NCCALCSIZE 去掉了，这里负责三件事：
/// 拖拽（交回系统 NCLBUTTON 循环）、双击最大化、右侧三个窗口按钮。
class AppTitleBar extends StatelessWidget {
  const AppTitleBar({
    super.key,
    required this.state,
    this.onRevive,
    this.windowControls = true,
  });

  static const height = 36.0;

  final AppState state;

  /// 安卓上既没有"窗口"也没有 user32：拖拽与最小化/最大化/关闭都不该出现。
  /// 保留标题条本身 —— 它是界面的一部分，不是系统边框。
  final bool windowControls;

  /// 引擎掉线时点状态文字可以一键重启
  final Future<void> Function()? onRevive;

  @override
  Widget build(BuildContext context) {
    final ok = state.status == EngineStatus.ready;
    final connecting = state.status == EngineStatus.connecting;
    final project = state.currentProject?.title ?? '';

    return Container(
      height: height,
      color: T.bg,
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart:
                  windowControls ? (_) => WindowChrome.startDrag() : null,
              onDoubleTap:
                  windowControls ? WindowChrome.toggleMaximize : null,
              child: MouseRegion(
                cursor: SystemMouseCursors.basic,
                child: Row(
                  children: [
                    const SizedBox(width: 12),
                    Container(
                      width: 16,
                      height: 16,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: T.accent,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      // 朱文印里那个字
                      child: const Text(Brand.seal,
                          style: TextStyle(
                              fontFamily: 'MaShanZheng',
                              fontFamilyFallback: ['KaiTi', '楷体', 'SimSun'],
                              fontSize: 11,
                              height: 1.0,
                              color: T.onAccent)),
                    ),
                    const SizedBox(width: 8),
                    Text(Brand.title,
                        style: ui(11.5,
                            weight: FontWeight.w600,
                            color: T.textDim)),
                    if (project.isNotEmpty) ...[
                      Text('  ｜  $project',
                          style: ui(10.5, color: T.textFaint),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                    ],
                    const Spacer(),
                  ],
                ),
              ),
            ),
          ),
          // 引擎状态：正常时只有一个点；掉线时必须说话，否则用户不知道书存不进去
          if (!ok)
            GestureDetector(
              onTap: connecting ? null : (onRevive ?? state.boot),
              child: Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  connecting ? '${state.statusDetail} · 连接中…' : '${state.statusDetail} · 点击重试',
                  style: ui(10, color: connecting ? T.accent : T.red),
                ),
              ),
            ),
          Tooltip(
            message: state.statusDetail,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: ok
                      ? T.green
                      : (connecting ? T.accent : T.red),
                ),
              ),
            ),
          ),
          if (windowControls) ...[
          _WinBtn(
              icon: Icons.remove,
              tooltip: '最小化',
              onTap: WindowChrome.minimizeWindow,
            ),
            _WinBtn(
              icon: Icons.crop_square,
              tooltip: '最大化',
              onTap: WindowChrome.toggleMaximize,
            ),
            _WinBtn(
              icon: Icons.close,
              tooltip: '关闭',
              danger: true,
              onTap: WindowChrome.closeWindow,
            ),
          ],
        ],
      ),
    );
  }
}

class _WinBtn extends StatefulWidget {
  const _WinBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool danger;

  @override
  State<_WinBtn> createState() => _WinBtnState();
}

class _WinBtnState extends State<_WinBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 40,
            height: AppTitleBar.height,
            alignment: Alignment.center,
            color: _hover
                ? (widget.danger ? T.accent : T.surfaceHover)
                : Colors.transparent,
            child: BrushIcon(
              widget.icon,
              size: 13,
              color: _hover && widget.danger ? T.onAccent : T.textDim,
            ),
          ),
        ),
      ),
    );
  }
}
