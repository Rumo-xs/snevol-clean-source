import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/studio_page.dart';

void main() {
  testWidgets('780 宽下配音台不应溢出', (tester) async {
    tester.view.physicalSize = const Size(780, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState(
      client: EngineClient(baseUrl: 'http://127.0.0.1:9', token: ''),
    );
    state.currentChapterId = 'ch001';
    state.setAudioTab(true);
    // 造一点角色数据，让"定声音"列表有内容
    state.audio.segments = [
      {'index': 0, 'kind': 'narration', 'speaker': '旁白', 'text': '开头。', 'path': '', 'dur': 0},
      {'index': 1, 'kind': 'dialogue', 'speaker': '陆春媛', 'text': '台词。', 'path': '', 'dur': 0},
    ];

    await tester.pumpWidget(MaterialApp(
      home: AnimatedBuilder(
        animation: state,
        builder: (_, _) => Scaffold(body: StudioPage(state: state)),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final err = tester.takeException();
    expect(err, isNull, reason: '780 宽下出现布局异常：$err');
  });
}
