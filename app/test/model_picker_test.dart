import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/core/models.dart';
import 'package:snevol/features/model_picker.dart';

/// 模型菜单的折叠分组。
///
/// 这组用例是被真实困扰逼出来的：网关一家带 138 个模型，
/// 平铺下来要滚十几屏，而且看不出哪个是 buddy、哪个是 trae。
/// 现在按「厂商 · 渠道」分组，默认只展开当前模型所在的那组。
void main() {
  ModelInfo m(String id, String label) => ModelInfo(
        id: id,
        label: label,
        ctxIn: 1000000,
        ctxOut: 50000,
        caps: const ['chat'],
        priceIn: 0,
        priceOut: 0,
        quality: const {},
      );

  AppState makeState() {
    final state = AppState(
      client: EngineClient(baseUrl: 'http://local', token: ''),
    );
    state.providers = [
      ProviderInfo(
        id: 'jethub',
        label: 'JetHub（内置）',
        protocol: 'openai',
        baseUrl: 'http://127.0.0.1:8472/v1',
        hasKey: true,
        keyMasked: '…abcd',
        models: [
          m('buddy/hy4-preview', 'Hy4 preview'),
          m('buddy/deepseek-v4.1-flash', 'DeepSeek-V4.1-Flash'),
          m('trae/DeepSeek-V4-Flash', 'DeepSeek-V4-Flash'),
          m('trae/glm-5.3-flash', 'GLM-5.3-Flash'),
          m('aggregate/kimi-k3', 'Kimi K3'),
        ],
      ),
      ProviderInfo(
        id: 'missing',
        label: '没配密钥的',
        protocol: 'openai',
        baseUrl: '',
        hasKey: false,
        keyMasked: '',
        models: [m('x', '不该出现的模型')],
      ),
    ];
    state.activeModel = 'jethub/buddy/hy4-preview';
    return state;
  }

  Future<void> openMenu(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Center(child: ModelPickerButton(state: state))),
    ));
    await tester.tap(find.byType(ModelPickerButton));
    await tester.pumpAndSettle();
  }

  testWidgets('按厂商 + 渠道分组，没密钥的厂商不出现', (tester) async {
    await openMenu(tester, makeState());

    expect(find.text('JETHUB（内置） · BUDDY'), findsOneWidget);
    expect(find.text('JETHUB（内置） · TRAE'), findsOneWidget);
    expect(find.text('JETHUB（内置） · 聚合'), findsOneWidget);
    expect(find.text('没配密钥的'), findsNothing);
    expect(find.text('不该出现的模型'), findsNothing);
    // 头部统计：5 个模型 / 3 组
    expect(find.textContaining('5 个'), findsOneWidget);
  });

  testWidgets('默认只展开当前模型所在的那组', (tester) async {
    await openMenu(tester, makeState());

    // 当前在 buddy：这一组的模型看得见
    // （'Hy4 preview' 同时出现在按钮上，所以用只在行里出现的另一个模型判断）
    expect(find.text('DeepSeek-V4.1-Flash'), findsOneWidget);
    // trae 与聚合收起：行不在树里
    expect(find.text('GLM-5.3-Flash'), findsNothing);
    expect(find.text('Kimi K3'), findsNothing);
  });

  testWidgets('点分组标题能折叠 / 展开', (tester) async {
    await openMenu(tester, makeState());

    await tester.tap(find.text('JETHUB（内置） · TRAE'));
    await tester.pumpAndSettle();
    expect(find.text('GLM-5.3-Flash'), findsOneWidget);

    // 再点收起
    await tester.tap(find.text('JETHUB（内置） · TRAE'));
    await tester.pumpAndSettle();
    expect(find.text('GLM-5.3-Flash'), findsNothing);
  });

  testWidgets('搜索会跨组筛，并自动摊开结果', (tester) async {
    await openMenu(tester, makeState());

    await tester.enterText(find.byType(TextField), 'glm');
    await tester.pumpAndSettle();

    // 只有命中的一组还在，且是展开的
    expect(find.text('GLM-5.3-Flash'), findsOneWidget);
    expect(find.text('JETHUB（内置） · BUDDY'), findsNothing);
    expect(find.text('DeepSeek-V4.1-Flash'), findsNothing);
    expect(find.text('Kimi K3'), findsNothing);
  });

  testWidgets('搜不到时给出明确文案', (tester) async {
    await openMenu(tester, makeState());
    await tester.enterText(find.byType(TextField), 'zzzz');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的模型'), findsOneWidget);
  });

  testWidgets('同一个面板可直接复用（正文写作模型就是这么用的）', (tester) async {
    final state = makeState();
    String? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          height: 400,
          child: ModelMenu(
            state: state,
            // 主模型是 buddy 的，这里故意选 trae 的：默认展开应跟着 selected 走，
            // 而不是跟着 state.activeModel 走
            selected: 'jethub/trae/glm-5.3-flash',
            onPick: (ref, _) => picked = ref,
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('GLM-5.3-Flash'), findsOneWidget);
    expect(find.text('DeepSeek-V4.1-Flash'), findsNothing);

    await tester.tap(find.text('GLM-5.3-Flash'));
    await tester.pumpAndSettle();
    expect(picked, 'jethub/trae/glm-5.3-flash');
  });

  testWidgets('点当前模型时 isSelected=true（菜单据此打开档位设置）', (tester) async {
    final state = makeState();
    var isSelected = false;
    String? picked;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          height: 400,
          child: ModelMenu(
            state: state,
            selected: 'jethub/buddy/hy4-preview',
            onPick: (ref, sel) {
              picked = ref;
              isSelected = sel;
            },
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Hy4 preview'));
    await tester.pumpAndSettle();
    expect(picked, 'jethub/buddy/hy4-preview');
    expect(isSelected, isTrue);
  });

  testWidgets('设置里的「正文写作模型」用的是同一个分组面板', (tester) async {
    final state = makeState();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showModelSettings(ctx, state, 'jethub/buddy/hy4-preview'),
            child: const Text('打开设置'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开设置'));
    await tester.pumpAndSettle();

    // 老实现是一个 176 项平铺的下拉框；现在是可点击字段
    expect(find.text('正文写作模型'), findsOneWidget);
    expect(find.textContaining('跟随主模型'), findsWidgets);

    await tester.tap(find.textContaining('跟随主模型').first);
    await tester.pumpAndSettle();

    // 字段点开是分组面板，不是下拉
    expect(find.text('跟随主模型'), findsWidgets); // 弹窗首行的"跟随主模型"
    expect(find.text('JETHUB（内置） · BUDDY'), findsOneWidget);
  });
}
