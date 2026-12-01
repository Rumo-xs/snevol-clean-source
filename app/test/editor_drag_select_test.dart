import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/studio_page.dart';

/// 正文的鼠标拖选走的是我们自己那层 `DragSelectLayer`（`Listener` + 
/// `RenderEditable.getPositionForPoint`），不依赖 Flutter 的手势竞技场。
///
/// 这一点很关键：用 `TestPointer` 注入的 down/move 能直接打到 `Listener`，
/// 所以**这个测试真的能跑出选区**（框架自带的拖选在测试里是出不了的，
/// 裸 `EditableText` 也出不了 —— 见 docs/IMAGE_GEN.md 的踩坑记录）。
void main() {
  testWidgets('鼠标拖过正文能形成选区', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState(
      client: EngineClient(baseUrl: 'http://127.0.0.1:9', token: ''),
    );
    state.currentChapterId = 'ch001';
    state.editor.text =
        '赵鬼医挽起袖子，从铜盆里舀水。水凉。他十指交搓，指缝对指缝，搓过三遍。';

    await tester.pumpWidget(MaterialApp(
      home: AnimatedBuilder(
        animation: state,
        builder: (_, _) => Scaffold(body: StudioPage(state: state)),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final rect = tester.getRect(find.byType(EditableText));
    final start = Offset(rect.left + 30, rect.top + 10);
    final p = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(p.down(start));
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 6; i++) {
      await tester.sendEventToBinding(p.move(start + Offset(i * 24.0, 0)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.sendEventToBinding(p.up());
    await tester.pump(const Duration(milliseconds: 200));

    final sel = state.editor.selection;
    expect(sel.isValid && !sel.isCollapsed, isTrue,
        reason: '兜底拖选没生效，selection=$sel');
    expect(state.editor.selection.textInside(state.editor.text).trim(),
        isNotEmpty);
  });

  testWidgets('单击只落光标，不形成选区', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState(
      client: EngineClient(baseUrl: 'http://127.0.0.1:9', token: ''),
    );
    state.currentChapterId = 'ch001';
    state.editor.text = '一二三四五六七八九十。';

    await tester.pumpWidget(MaterialApp(
      home: AnimatedBuilder(
        animation: state,
        builder: (_, _) => Scaffold(body: StudioPage(state: state)),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final rect = tester.getRect(find.byType(EditableText));
    await tester.tapAt(Offset(rect.left + 20, rect.top + 10),
        kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 150));

    expect(state.editor.selection.isCollapsed, isTrue);
  });
}
