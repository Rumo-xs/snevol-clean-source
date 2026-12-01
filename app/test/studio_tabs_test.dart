import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/audio_studio_page.dart';
import 'package:snevol/features/studio_page.dart';

void main() {
  testWidgets('写作台有正文/配音页签，切过去主体换成配音面板', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState(
      client: EngineClient(baseUrl: 'http://127.0.0.1:9', token: ''),
    );
    state.currentChapterId = 'ch001';
    state.editor.text = '油灯只压着一层光。';

    // 真机上 Shell 用 AnimatedBuilder 监听 state；这里补同一层，
    // 否则 setAudioTab 后 StudioPage 不会重建（它是 Stateless）
    await tester.pumpWidget(MaterialApp(
      home: AnimatedBuilder(
        animation: state,
        builder: (_, _) => Scaffold(body: StudioPage(state: state)),
      ),
    ));
    await tester.pump();

    expect(find.text('正文'), findsOneWidget);
    expect(find.text('配音'), findsOneWidget);
    expect(find.byType(AudioStudioPanel), findsNothing);

    await tester.tap(find.text('配音'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(state.audioTab, isTrue, reason: '点了配音页签应切换状态');
    expect(find.byType(AudioStudioPanel), findsOneWidget, reason: '主体应换成配音面板');

    await tester.tap(find.text('正文'));
    await tester.pump();
    expect(state.audioTab, isFalse);
    expect(find.byType(AudioStudioPanel), findsNothing);
  });
}
