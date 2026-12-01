import 'dart:io';

/// 触控尺寸。
///
/// 桌面那套工具条是按鼠标精度做的：按钮 30×28、整条 40 高 —— 鼠标点得准，
/// 手指点不准（iOS HIG 44、Material 48）。平板跑的是同一个 Shell，
/// 所以尺寸必须按"当前是手指还是鼠标"切换，而不是另做一套界面。
class Touch {
  Touch._();

  static bool get on => Platform.isAndroid || Platform.isIOS;

  /// 底部格式工具条高度
  static double get barHeight => on ? 58 : 40;

  /// 工具条按钮
  static double get btnW => on ? 46 : 30;
  static double get btnH => on ? 42 : 28;

  /// 弹出菜单项高度
  static double get menuItem => on ? 48 : 34;

  /// 图标放大一点，手指按住时更容易看清
  static double get iconSize => on ? 17 : 15;
}
