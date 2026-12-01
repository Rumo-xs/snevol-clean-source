import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/core/title_bar.dart';
import 'package:snevol/features/shell.dart';
import 'package:snevol/mobile/mobile_shell.dart';

/// 移动端外壳的三条硬约束：
///   1. 手机用底栏、平板用侧轨（不是同一套布局拉伸）；
///   2. **不侵占通知栏** —— 内容顶边必须在 `MediaQuery.padding.top` 之下；
///   3. 空书架要指向主操作。
AppState _state() => AppState(
      client: EngineClient(baseUrl: 'http://local', token: ''),
    );

Widget _host(AppState state, {required Size size, double topInset = 0}) {
  return MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(
        size: size,
        padding: EdgeInsets.only(top: topInset, bottom: 0),
        viewPadding: EdgeInsets.only(top: topInset),
        devicePixelRatio: 1,
      ),
      child: MobileShell(state: state, onRevive: () async {}),
    ),
  );
}

void main() {
  testWidgets('手机：底部标签栏，无侧轨', (tester) async {
    tester.view.physicalSize = const Size(400, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(_state(), size: const Size(400, 860)));
    await tester.pumpAndSettle();

    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
    // 5 个一级入口（规范上限）：书架 / 写作 / 知识 / 技能 / 设置
    // 「设定」不占位，从写作页右上角进 —— 它是这本书的附属，不是一级目的地
    expect(find.byType(NavigationDestination), findsNWidgets(5));
    for (final label in ['书架', '写作', '知识', '技能', '设置']) {
      expect(
        find.descendant(
            of: find.byType(NavigationBar), matching: find.text(label)),
        findsOneWidget,
        reason: '底栏缺少入口：$label',
      );
    }
  });

  testWidgets('平板：侧轨替代底栏', (tester) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(_state(), size: const Size(900, 1200)));
    await tester.pumpAndSettle();

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    // 平板侧轨 6 个：多出来的「设定」只在平板出现（横向空间够）
    for (final label in ['书架', '写作', '设定', '知识', '技能', '设置']) {
      expect(
        find.descendant(
            of: find.byType(NavigationRail), matching: find.text(label)),
        findsOneWidget,
        reason: '侧轨缺少入口：$label',
      );
    }
  });

  testWidgets('不侵占通知栏：内容从状态栏下沿开始', (tester) async {
    tester.view.physicalSize = const Size(400, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const inset = 28.0;
    await tester.pumpWidget(
        _host(_state(), size: const Size(400, 860), topInset: inset));
    await tester.pumpAndSettle();

    // 搜索框是页面第一个可交互元素：它的顶边必须在状态栏之下。
    // （'书架' 同时出现在标题和底栏标签里，不能直接用它定位。）
    final fieldTop = tester.getTopLeft(find.byType(TextField).first).dy;
    expect(fieldTop, greaterThanOrEqualTo(inset));
    // 底栏仍在屏幕内，没被挤出可视区
    final navTop = tester.getTopLeft(find.byType(NavigationBar)).dy;
    expect(navTop, lessThan(860));
  });

  test('画布缩放：双击循环，双指夹在 0.8–1.8', () {
    final s = _state();
    expect(s.editorZoom, 1.0);
    s.cycleEditorZoom();
    expect(s.editorZoom, closeTo(1.15, 0.001));
    s.cycleEditorZoom();
    expect(s.editorZoom, closeTo(1.30, 0.001));
    s.cycleEditorZoom();
    expect(s.editorZoom, closeTo(0.85, 0.001));
    s.cycleEditorZoom();
    expect(s.editorZoom, 1.0, reason: '循环要回到 100%');
    // 捏合给的是连续值，必须夹住，否则会把正文放大到离谱
    s.setEditorZoom(3.0);
    expect(s.editorZoom, 1.8);
    s.setEditorZoom(0.1);
    expect(s.editorZoom, 0.8);
  });

  testWidgets('平板走桌面外壳：同一个 Shell，只是关掉窗口按钮', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final s = _state();
    await tester.pumpWidget(MaterialApp(
      home: Shell(state: s, windowControls: false),
    ));
    await tester.pumpAndSettle();
    // 桌面外壳原样复用：标题条在，但窗口按钮被关掉（安卓没有窗口）
    expect(find.byType(Shell), findsOneWidget);
    expect(
        tester.widget<AppTitleBar>(find.byType(AppTitleBar)).windowControls,
        isFalse);

    await tester.pumpWidget(MaterialApp(home: Shell(state: s)));
    await tester.pumpAndSettle();
    expect(
        tester.widget<AppTitleBar>(find.byType(AppTitleBar)).windowControls,
        isTrue,
        reason: '桌面端仍然要有最小化/最大化/关闭');
  });

  testWidgets('空书架：说明 + 主操作 + 示例入口', (tester) async {
    tester.view.physicalSize = const Size(400, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(_state(), size: const Size(400, 860)));
    await tester.pumpAndSettle();

    expect(find.text('书架还是空的'), findsOneWidget);
    expect(find.text('写第一本'), findsOneWidget);
  });
}
