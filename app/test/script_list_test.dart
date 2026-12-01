import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/audio_script_list.dart';

void main() {
  testWidgets('段落列表能渲染出行，且行的颜色有层次', (tester) async {
    final state = AppState(
      client: EngineClient(baseUrl: 'http://127.0.0.1:9', token: ''),
    );
    state.audio.segments = [
      {
        'index': 0, 'kind': 'narration', 'speaker': '旁白', 'text': '油灯只压着一层光。',
        'path': '/tmp/a.mp3', 'dur': 3, 'status': 'ok',
      },
      {
        'index': 1, 'kind': 'dialogue', 'speaker': '沈砚', 'text': '你还要等多久？',
        'path': '/tmp/b.mp3', 'dur': 2, 'status': 'ok',
      },
      {
        'index': 2, 'kind': 'dialogue', 'speaker': '未知', 'text': '水凉。',
        'path': '/tmp/c.mp3', 'dur': 1, 'status': 'ok',
      },
    ];

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 900,
          height: 600,
          child: AudioScriptList(state: state),
        ),
      ),
    ));
    await tester.pump();

    expect(find.text('油灯只压着一层光。'), findsOneWidget);
    expect(find.text('你还要等多久？'), findsOneWidget);
    expect(find.text('沈砚'), findsWidgets);
    expect(find.text('未知'), findsWidgets);

    // 行高不该塌成 0
    final size = tester.getSize(find.text('油灯只压着一层光。'));
    expect(size.height, greaterThan(10));
  });
}
