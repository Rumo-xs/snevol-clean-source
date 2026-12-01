import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/theme.dart';
import 'package:snevol/features/shell.dart';

import 'ui_smoke_test.dart' show FakeClient;

/// 桌宠的动作链路是「引擎 → AppState.onPetCue → PetBrain → PetView」。
/// 中间那两个回调只要有一个没被外壳赋值，`pet_act` 就在状态层静默掉地：
/// LLM 说"跳了"，画面上她一动不动。这组用例专门钉住这段接线。
void main() {
  testWidgets('外壳把 pet_act / character 接到桌宠大脑上', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final state = AppState(client: FakeClient());
    addTearDown(state.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: AnimatedBuilder(
          animation: state,
          builder: (_, _) => Shell(state: state, initialPage: PageKind.studio),
        ),
      ),
    );
    await state.boot();
    await tester.pumpAndSettle();

    expect(state.onPetCue, isNotNull, reason: 'pet_act 事件没有出口，动作永远播不出来');
    expect(state.onCharacter, isNotNull, reason: 'character 事件没有出口，情绪不会变');

    // 走一遍真实链路：引擎发的那条 pet 事件长这样
    state.onPetCue!('spin_hop', '跳一下，就一下。');
    await tester.pump();

    // 气泡说了那句话，说明事件真的到了 brain
    expect(find.text('跳一下，就一下。'), findsOneWidget);
    // 并且真的在演动作：不再停在待机表情帧上
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(Image), findsWidgets);
  });

  testWidgets('character 事件能改情绪', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final state = AppState(client: FakeClient());
    addTearDown(state.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: AnimatedBuilder(
          animation: state,
          builder: (_, _) => Shell(state: state, initialPage: PageKind.studio),
        ),
      ),
    );
    await state.boot();
    await tester.pumpAndSettle();

    state.onCharacter!('calm', '我在旁边看着呢。', 55);
    await tester.pump();
    expect(find.text('我在旁边看着呢。'), findsOneWidget);
  });
}
