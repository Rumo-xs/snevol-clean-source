import 'package:flutter/material.dart';

import 'ink_border.dart';

/// 设计令牌。所有颜色只从这里取，禁止在页面里写死色值。
class T {
  // 纸白。不是"深色模式换皮"：整个界面是浅色稿纸，正文区是白页压在灰纸桌上。
  // 长时间写作，浅底 + 硬边比暗色更能压住注意力。
  static const bg = Color(0xFFF2EEE6);        // 桌面（灰纸）
  static const surface = Color(0xFFFBF9F4);    // 面板
  static const surfaceAlt = Color(0xFFFFFFFF); // 浮层/对话框
  static const surfaceHover = Color(0xFFEDE8DC);
  static const border = Color(0xFFDDD6C7);
  static const borderStrong = Color(0xFFC3BAa8);

  // 墨色正文
  static const text = Color(0xFF1B1916);
  static const textDim = Color(0xFF5B554A);

  /// 正文常态墨色：比 textDim 深一档。
  ///
  /// 宋体在 13px 上下笔画很细，用 textDim 排在米色纸上会"发虚" ——
  /// 不是对比度不够，是笔画太细撑不住。
  static const textBody = Color(0xFF433D33);
  static const textFaint = Color(0xFF8B8375);

  // 印章朱砂
  static const accent = Color(0xFFB0342A);
  static const accentDim = Color(0xFF8A2820);
  static const accentSoft = Color(0x1FB0342A);
  static const onAccent = Color(0xFFFFF9F4);

  static const green = Color(0xFF4F7A5A);
  static const red = Color(0xFFB0342A);
  static const blue = Color(0xFF3F6A8E);

  // 侧栏 / 状态栏：比桌面再深一档，形成"框"
  static const chrome = Color(0xFFE7E1D3);

  /// 控件圆角（按钮、输入框、chip）
  static const radius = 8.0;
  static const radiusSm = 6.0;

  /// 区域圆角：导航栏 / 书库 / 正文 / 对话面板各自是一块圆角板
  static const panelRadius = 16.0;

  /// 板与板之间的缝。
  ///
  /// 原来是 8 —— 三块板子贴得太近，视线在交界处会黏住，
  /// 尤其正文和 Agent 那两个都是白底，中间那道缝几乎看不出来。
  /// 加宽到 12 之后，"这是三个区域"这件事一眼就成立。
  static const gutter = 12.0;

  /// 卡片/浮层的投影。浅色底上要更实一点，否则没有层次。
  static const shadow = Color(0x1F000000);

  /// 面板底纹：上白下纸，给纯色块一点体积感。
  static const panelGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFFFFFFFF), Color(0xFFF7F3EA)],
  );

  /// 1px 分隔高光
  static const hairline = Color(0x14000000);

  /// 正文页（编辑器里那张"纸"）
  static const paper = Color(0xFFFFFFFF);

  // 墨线：界面上的边框一律用带透明的墨色，而不是灰。灰是"UI 线"，墨是"画的线"。
  static const inkLine = Color(0x442A2723);      // 1px 常规边
  static const inkLineFaint = Color(0x1F2A2723);  // 分隔/内层
  static const inkSoft = Color(0x142A2723);       // 悬停底
  static const inkFill = Color(0xFF2A2723);       // 实心墨块

  // UI 无衬线；正文衬线。两者必须不同族，才有"在写作"的感觉。
  static const uiFont = 'Microsoft YaHei UI';

  /// 衬线正文字体族。**必须给具体族名**：只写 fontFamilyFallback 的话，
  /// Flutter 会先用默认族（雅黑）排字，中文根本不缺字，fallback 永远轮不到 ——
  /// 结果就是"衬线"样式全是黑体（知识库正文踩过这个坑）。
  static const serifFamily = 'Noto Serif SC';
  static const serifFallback = <String>[
    'Source Han Serif SC',
    'Noto Serif CJK SC',
    'Songti SC',
    'SimSun',
    // SimSun 的笔画在 14px 屏幕上太细，排在纸色底上会"发灰"；
    // Noto/思源宋体笔画均匀，同字号下明显更清楚，所以排在前面。
  ];
}

TextStyle ui(double size, {FontWeight weight = FontWeight.w400, Color? color, double? height}) {
  return TextStyle(
    fontFamily: T.uiFont,
    fontSize: size,
    fontWeight: weight,
    color: color ?? T.text,
    height: height ?? 1.5,
    letterSpacing: 0.1,
  );
}

/// 数字专用样式：UI 字体 + 等宽数字。
///
/// 为什么单列一个：界面上的数字一度跟着标题走 `InkTitle.style()`（马善政毛笔楷书），
/// 结果 `221` 的末位 1 被写成竖钩，看着像 `22l`；`0` 也糊成一团。
/// 书法体只承担标题，数字一律回到无衬线 + tabular figures，位数才对得齐。
TextStyle number(double size, {Color? color, FontWeight weight = FontWeight.w600}) {
  return ui(size, weight: weight, color: color, height: 1.15).copyWith(
    fontFeatures: const [FontFeature.tabularFigures()],
  );
}


TextStyle serif(double size, {Color? color, double? height}) {
  return TextStyle(
    fontFamily: T.serifFamily,
    fontFamilyFallback: T.serifFallback,
    fontSize: size,
    color: color ?? T.text,
    height: height ?? 1.9,
    letterSpacing: 0.3,
  );
}

ThemeData buildTheme() {
  const scheme = ColorScheme.light(
    primary: T.accent,
    onPrimary: T.onAccent,
    secondary: T.blue,
    surface: T.surface,
    onSurface: T.text,
    error: T.red,
    outline: T.border,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.light,
    colorScheme: scheme,
    scaffoldBackgroundColor: T.bg,
    canvasColor: T.bg,
    dividerColor: T.border,
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    fontFamily: T.uiFont,
    textTheme: TextTheme(
      bodyMedium: ui(13.5),
      bodySmall: ui(12, color: T.textDim),
      titleMedium: ui(15, weight: FontWeight.w600),
      titleSmall: ui(13, weight: FontWeight.w600, color: T.textDim),
      labelSmall: ui(11, color: T.textFaint),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: T.surfaceAlt,
        borderRadius: BorderRadius.circular(T.radiusSm),
        border: Border.all(color: T.inkLine),
      ),
      textStyle: ui(12, color: T.text),
      waitDuration: const Duration(milliseconds: 400),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: WidgetStateProperty.all(8),
      radius: const Radius.circular(4),
      thumbColor: WidgetStateProperty.all(T.borderStrong),
      crossAxisMargin: 2,
    ),
    // 边框统一：分隔线、对话框、菜单都从这三个令牌取，避免各处各写一套
    // 全部改成墨色毛边：Material 的直角灰框一眼就是"网页控件"
    dividerTheme:
        const DividerThemeData(color: T.inkLineFaint, thickness: 1, space: 1),
    dialogTheme: const DialogThemeData(
      backgroundColor: T.surfaceAlt,
      surfaceTintColor: Colors.transparent,
      shape: BrushBorder(
        radius: 10,
        seed: 23,
        side: BorderSide(color: T.inkLine, width: 1),
      ),
    ),
    popupMenuTheme: const PopupMenuThemeData(
      color: T.surfaceAlt,
      surfaceTintColor: Colors.transparent,
      shape: BrushBorder(
        radius: 8,
        seed: 31,
        side: BorderSide(color: T.inkLine, width: 1),
      ),
    ),
    // 按钮：一律墨色。朱砂只留给印章和"危险动作"，红按钮多了就不是水墨了。
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: T.inkFill,
        foregroundColor: T.onAccent,
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        textStyle: ui(12, weight: FontWeight.w500),
        shape: const BrushBorder(
          radius: 6,
          seed: 41,
          side: BorderSide(color: Colors.transparent, width: 0),
        ),
      ).copyWith(
        overlayColor: WidgetStateProperty.all(const Color(0x14FFFFFF)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: T.text,
        backgroundColor: Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        textStyle: ui(12, weight: FontWeight.w500),
        side: const BorderSide(color: T.inkLine, width: 1),
        shape: const BrushBorder(
          radius: 6,
          seed: 47,
          side: BorderSide(color: T.inkLine, width: 1),
        ),
      ).copyWith(
        overlayColor: WidgetStateProperty.all(T.inkSoft),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: T.textDim,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        textStyle: ui(12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      ).copyWith(
        overlayColor: WidgetStateProperty.all(T.inkSoft),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: T.textDim,
        highlightColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      ).copyWith(overlayColor: WidgetStateProperty.all(T.inkSoft)),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: T.inkSoft,
      selectedColor: T.inkFill,
      side: const BorderSide(color: Colors.transparent),
      labelStyle: ui(10.5, color: T.textDim),
      secondaryLabelStyle: ui(10.5, color: T.onAccent),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      shape: const BrushBorder(
        radius: 4,
        seed: 53,
        side: BorderSide(color: T.inkLine, width: 1),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: T.surfaceAlt,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(T.radiusSm),
        borderSide: const BorderSide(color: T.inkLine),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(T.radiusSm),
        borderSide: const BorderSide(color: T.inkLine),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(T.radiusSm),
        borderSide: const BorderSide(color: T.accent, width: 1.2),
      ),
      hintStyle: ui(13, color: T.textFaint),
      labelStyle: ui(13, color: T.textDim),
    ),
  );
}
