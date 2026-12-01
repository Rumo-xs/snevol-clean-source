import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/theme.dart';
import 'package:snevol/features/shell.dart';

import 'ui_smoke_test.dart' show FakeClient;

/// 自动写作的任务轮询走这里，不碰真实引擎。
class AutoFakeClient extends FakeClient {
  Map<String, dynamic> task = {
    'id': 't001',
    'phase': 'running',
    'goal': '写一本关于下岗潮的小说',
    'nodes': [
      {'id': 'n1', 'kind': 'premise', 'title': '定前提', 'phase': 'done'},
      {'id': 'n2', 'kind': 'cast', 'title': '设计人物', 'phase': 'running'},
      {'id': 'n3', 'kind': 'outline', 'title': '排大纲', 'phase': 'pending'},
    ],
  };

  @override
  Future<Map<String, dynamic>> createAutoTask(
    String pid, {
    required String goal,
    int chapters = 3,
    String model = '',
  }) async =>
      {'task': task, 'job': 'autowrite:t001'};

  @override
  Future<Map<String, dynamic>> autoTask(String pid, String tid) async =>
      {'task': task, 'events': const []};
}

void main() {
  testWidgets('自动写作：进度条跟着任务节点走，能收起', (tester) async {
    final fake = AutoFakeClient();
    final state = AppState(client: fake);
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
    await state.openProject('p1');
    await tester.pumpAndSettle();

    // 没有任务时不占位置
    expect(find.text('自动写作'), findsNothing);

    await state.startAutoWrite('写一本关于下岗潮的小说', chapters: 3);
    await tester.pump();

    expect(state.autoRunning, isTrue);
    expect(find.text('自动写作'), findsOneWidget);
    // 3 个节点里 1 个完成
    expect(find.text('1/3'), findsOneWidget);
    // 正在跑的节点标题要能看见，否则「跑到哪了」还是不知道
    expect(find.textContaining('设计人物'), findsWidgets);

    // 收起：进度条消失，状态清空
    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(find.text('自动写作'), findsNothing);
    expect(state.autoTask, isNull);

    // 轮询定时器必须被收掉，否则测试收尾会因为 pending timer 整条挂掉
    state.dismissAutoTask();
  });

  testWidgets('自动写作入口在加号菜单里，三档章数', (tester) async {
    final state = AppState(client: AutoFakeClient());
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
    await state.openProject('p1');
    await tester.pumpAndSettle();

    // 加号是 BrushIcon（把 IconData 换成汉字），find.byIcon 找不到，用 key
    await tester.tap(find.byKey(const ValueKey('agent-plus')));
    await tester.pumpAndSettle();

    expect(find.text('自动写 2 章'), findsOneWidget);
    expect(find.text('自动写 3 章'), findsOneWidget);
    expect(find.text('自动写 5 章'), findsOneWidget);
  });
}
