import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/pet/pet_brain.dart';
import 'package:snevol/features/pet/pet_view.dart';

/// 动作序列真的会换图：走路时读 `walk_0N.png`，播完回到表情帧。
/// 这条专门防"资源名写错但编译通过"——那种错只有跑起来才看得见。
class _Stub extends EngineClient {
  _Stub() : super(baseUrl: 'http://127.0.0.1:1', token: 't');
}

String? currentAsset(WidgetTester tester) {
  final img = tester.widgetList<Image>(find.byType(Image)).last;
  final provider = img.image;
  return provider is AssetImage ? provider.assetName : null;
}

void main() {
  late AppState state;
  late PetBrain brain;

  setUp(() {
    state = AppState(client: _Stub());
    brain = PetBrain(state);
  });

  tearDown(() {
    brain.dispose();
    state.dispose();
  });

  testWidgets('待机时用表情帧', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();
    expect(currentAsset(tester), 'assets/pet/calm.png');
  });

  testWidgets('触发走路：中间会出现走路帧，播完回表情帧', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();

    brain.trigger(PetAction.walk);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));

    // 首位是正面（和待机同朝向，所以能硬切）
    expect(currentAsset(tester), 'assets/pet/t_front.png');

    // 序列里必然经过走路帧（不依赖具体时长：采样 6 次，至少命中一次）
    final seen = <String>{};
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 120));
      seen.add(currentAsset(tester) ?? '');
    }
    expect(
      seen.any((a) => a.contains('walk_')),
      isTrue,
      reason: '走路序列里没出现走路帧，采样到的是 $seen',
    );

    // 播完回 idle 和表情帧（走路现在拉到 2 秒，留足余量）
    await tester.pump(const Duration(milliseconds: 1800));
    expect(brain.action, PetAction.idle);
    expect(currentAsset(tester), 'assets/pet/calm.png');
  });

  test('走路位移曲线：单程四步，等距，到站保持', () {
    // 朝左（dir=-1）：0 正面 / 1 侧面 / 2-5 四步 / 6-8 收步站定
    final d = [for (var i = 0; i < 9; i++) PetView.walkDrift(i, -1, 236)];

    expect(d[0], 0);
    expect(d[1], 0);

    // 四步必须等距 —— 匀速平移是"走"而不是"滑"的关键
    final steps = [for (var i = 3; i <= 5; i++) d[i] - d[i - 1]];
    for (final s in steps) {
      expect(s, closeTo(steps.first, 0.01), reason: '步长不均：$steps');
    }
    expect(steps.first, lessThan(-20), reason: '每帧位移太小');

    // 到站后不再移动（这一段是在原地收步站定），净位移 = 一个身宽的 0.48
    expect(d[5], closeTo(-236 * 0.48, 0.01));
    expect(d.sublist(5), everyElement(closeTo(-236 * 0.48, 0.01)));

    // 朝右是镜像的，
    expect(PetView.walkDrift(5, 1, 236), closeTo(236 * 0.48, 0.01));
    expect(PetView.walkTravel(-1, 236), closeTo(-236 * 0.48, 0.01));
    expect(PetView.walkTravel(1, 236), closeTo(236 * 0.48, 0.01));
  });

  testWidgets('走完真的留在新位置：不弹回原位', (tester) async {
    // 复刻外壳的摆放方式：PetView 只报位移，位置由外层持有
    var shift = 0.0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(builder: (context, setState) {
          return Transform.translate(
            offset: Offset(shift, 0),
            child: PetView(
              brain: brain,
              shiftX: shift,
              onTravel: (dx) => setState(() => shift += dx),
            ),
          );
        }),
      ),
    ));
    await tester.pump();

    double x() => tester.getTopLeft(find.byType(Image)).dx;
    final x0 = x();

    brain.trigger(PetAction.walk);
    await tester.pump();

    var minX = x0;
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      if (x() < minX) minX = x();
    }
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }

    expect(brain.action, PetAction.idle);
    // 朝左 9 帧 × 110ms ≈ 1s，位移交给外层之后她应该"停在新位置"
    expect(shift, closeTo(-236 * 0.48, 0.5), reason: '净位移没交出来');
    expect(
      (x() - x0).abs(),
      closeTo(236 * 0.48, 1),
      reason: '走完没有留在新位置（弹回原位了）',
    );
    expect(x0 - minX, greaterThan(90), reason: '途中位移太小看不出在走');
  });

  testWidgets('走到边上会往回走，不会一路飘出画面', (tester) async {
    var shift = 0.0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(builder: (context, setState) {
          return Transform.translate(
            offset: Offset(shift, 0),
            child: PetView(
              brain: brain,
              shiftX: shift,
              onTravel: (dx) => setState(() => shift += dx),
            ),
          );
        }),
      ),
    ));
    await tester.pump();

    // 连走三段：前两段朝左，第三段必须折返
    final dirs = <double>[];
    for (var run = 0; run < 3; run++) {
      brain.trigger(PetAction.walk);
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      dirs.add(shift);
    }
    expect(dirs[0], closeTo(-113, 2));
    expect(dirs[1], closeTo(-226, 2));
    // 折返：shift 是"偏左多少"，往回走就是往 0 的方向回升
    expect(dirs[2], greaterThan(dirs[1]), reason: '第三段应该往回走：$dirs');
  });

  test('跳跃腾空曲线：蹲 → 蹬 → 顶点 → 落 → 站', () {
    final l = [for (var i = 0; i < 7; i++) PetView.jumpLift(i, 236)];

    // 起止都贴地
    expect(l[0], 0);
    expect(l[6], 0);
    // 蓄力帧要往下压一点，否则看不出"蹲"
    expect(l[1], lessThan(0));
    // 顶点差不多四分之一身高的三分之一 —— 40px 已经够看出离地
    expect(l[3], closeTo(236 * 0.17, 0.01));
    expect(l[3], greaterThan(35));
    // 上升段单调增、下落段单调减
    expect(l[2], greaterThan(l[1]));
    expect(l[3], greaterThan(l[2]));
    expect(l[4], lessThan(l[3]));
    expect(l[5], lessThan(l[4]));
  });

  testWidgets('跳跃真的会离地：中途的画面上移，落地回到原位', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();

    double y() => tester.getTopLeft(find.byType(Image)).dy;
    brain.trigger(PetAction.jump);
    await tester.pump();
    final y0 = y();

    var minY = y0;
    // 40ms 一采：跳跃用缓动相位，顶点那一帧只占约 100ms，
    // 按 120ms 采会正好跨过去（量到 17.7px 那种假结果）。
    for (var i = 0; i < 26; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      if (y() < minY) minY = y();
    }
    expect(
      y0 - minY,
      greaterThan(25),
      reason: '最高只离地 ${(y0 - minY).toStringAsFixed(1)}px —— 看不出是跳',
    );

    await tester.pump(const Duration(milliseconds: 400));
    expect(brain.action, PetAction.idle);
    expect((y() - y0).abs(), lessThan(3), reason: '落地必须回到地面');
  });

  testWidgets('视线：八个方向的素材映射', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();

    // (gx, gy) → 期望素材。没有素材的方向要退到相邻方向，不能跳回正面
    expect(PetView.gazeAsset(0, 0), isNull);
    expect(PetView.gazeAsset(-1, 0), 'assets/pet/look_l.png');
    expect(PetView.gazeAsset(1, 0), 'assets/pet/look_r.png');
    expect(PetView.gazeAsset(0, -1), 'assets/pet/look_up.png');
    expect(PetView.gazeAsset(0, 1), 'assets/pet/look_d.png');
    expect(PetView.gazeAsset(-1, 1), 'assets/pet/look_dl.png');
    expect(PetView.gazeAsset(1, 1), 'assets/pet/look_dr.png');
    expect(PetView.gazeAsset(-1, -1), 'assets/pet/look_ul.png');
    // 右上没有单独素材 → 退到 look_up
    expect(PetView.gazeAsset(1, -1), 'assets/pet/look_up.png');
  });

  testWidgets('看稿用 reading 帧本身（它已经低头了，不再叠视线帧）', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();
    state.editor.text = '她把灯芯挑亮了一点。';
    state.notifyListeners();
    await tester.pump();
    expect(currentAsset(tester), 'assets/pet/reading.png');
  });

  testWidgets('鼠标进到她身上：视线跟着鼠标走', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();

    final box = tester.getRect(find.byType(PetView));
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: box.center);
    addTearDown(gesture.removePointer);

    // 右上角：dx>0、dy<-0 → 右上（没有右上素材，退到 look_up）
    // hover 有 90ms 防抖（避免鼠标在交界处抖动时来回跳）
    await gesture.moveTo(Offset(box.right - 12, box.top + 40));
    await tester.pump(const Duration(milliseconds: 120));
    expect(currentAsset(tester), 'assets/pet/look_up.png');

    // 左下角
    await gesture.moveTo(Offset(box.left + 12, box.bottom - 40));
    await tester.pump(const Duration(milliseconds: 120));
    expect(currentAsset(tester), 'assets/pet/look_dl.png');
  });

  testWidgets('动作期间只画一层：不存在双影，也不存在交叉淡入', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    await tester.pump();

    for (final a in [PetAction.walk, PetAction.turn, PetAction.jump]) {
      brain.trigger(a);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200)); // 序列中段
      // 两张不同姿势叠在一起，只有重叠处不透明 —— 那正是"发虚"的来源。
      // 这条守住：任何时刻只允许一张图。
      expect(find.byType(Image), findsOneWidget, reason: '$a 期间不该有第二层图');
      expect(find.byType(Opacity), findsNothing, reason: '$a 期间不该有半透明叠加');
      brain.actionFinished();
      await tester.pump();
    }
  });

  testWidgets('委屈时换成 sad 帧', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PetView(brain: brain))));
    state.agentStopped = '用户中断';
    state.notifyListeners();
    await tester.pump();
    expect(currentAsset(tester), 'assets/pet/sad.png');
  });
}
