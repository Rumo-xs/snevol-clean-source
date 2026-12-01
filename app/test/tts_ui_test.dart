import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/audio_inline.dart';
import 'package:snevol/features/editor_toolbar.dart';
import 'package:snevol/features/settings_page.dart';

/// 只验"能画出来、不溢出、两栏都在"。
///
/// 不去断言具体像素：这一条工具栏会随字体与 Touch 尺寸变，
/// 把坐标写进测试，等于每次调样式都要改测试 —— 那种测试没人会维护。
AppState _state() {
  final s = AppState(
    client: EngineClient(baseUrl: 'http://127.0.0.1:9', token: ''),
  );
  s.editor.text = '雨下了整整三天。\n\n“你还要等到什么时候？”沈砚问。';
  return s;
}

void main() {
  testWidgets('工具栏同时有音频栏与文字栏，且不溢出', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: EditorToolbar(state: _state())),
    ));

    expect(find.text('配音'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('B'), findsOneWidget);
    // 有溢出时 Flutter 会抛异常，pump 后 takeException 应为 null
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置页有「有声 TTS」标签，引擎不可用时也不白屏', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = _state();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SettingsPage(state: state)),
    ));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('有声 TTS'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有配音数据时内联层不占空间', (tester) async {
    final state = _state();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 600,
          height: 400,
          child: InlineAudioLayer(
            state: state,
            text: state.editor.text,
            style: const TextStyle(fontSize: 16, height: 1.9),
            width: 500,
          ),
        ),
      ),
    ));
    expect(find.byType(Positioned), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
