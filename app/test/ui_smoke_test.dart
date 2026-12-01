import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/core/models.dart';
import 'package:snevol/core/theme.dart';
import 'package:snevol/features/agent_panel.dart';
import 'package:snevol/features/shell.dart';

/// 用内存数据替掉网络，专门验证界面装配与交互，不碰真实引擎。
class FakeClient extends EngineClient {
  FakeClient() : super(baseUrl: 'http://127.0.0.1:1', token: 't');

  bool healthy = true;

  @override
  Future<bool> health() async => healthy;

  @override
  Future<List<ProviderInfo>> providers() async => [
        ProviderInfo(
          id: 'fake',
          label: 'Fake Cloud',
          protocol: 'openai',
          baseUrl: 'https://example.invalid/v1',
          hasKey: true,
          keyMasked: 'sk-1…abcd',
          models: [
            ModelInfo(
              id: 'fake-large',
              label: 'Fake Large',
              ctxIn: 128000,
              ctxOut: 8192,
              caps: const ['long_form', 'json'],
              priceIn: 0.5,
              priceOut: 1.5,
              quality: const {'prose': 4},
            ),
          ],
        ),
      ];

  @override
  Future<List<WorkspaceEntry>> workspaceTree() async => [
        WorkspaceEntry(path: '第一卷/第一章 归墟.md', name: '第一章 归墟.md', size: 120),
      ];

  @override
  Future<List<ProjectInfo>> projects() async => [
        ProjectInfo(
          id: 'p1',
          title: '归墟',
          premise: '民国小镇，沈砚与一个不肯露面的东西共处一室。',
          genre: '悬疑',
          chapters: [
            ChapterInfo(
              id: 'ch001',
              title: '第一章 归墟',
              order: 1,
              words: 516,
              summary: '沈砚夜里上阁楼，影子异常，黑暗中有人应声。',
            ),
            ChapterInfo(id: 'ch002', title: '第二章 来客', order: 2),
          ],
        ),
      ];

  @override
  Future<ProjectInfo> fetchProject(String pid) async => (await projects()).first;

  @override
  Future<String> readChapter(String pid, String cid) async =>
      '雨是从后半夜开始下的。\n\n沈砚推开阁楼的门时，木轴发出一声干涩的呻吟。';

  @override
  Future<ChapterInfo> saveChapter(String pid, String cid, String content) async =>
      ChapterInfo(id: cid, title: '第一章 归墟', order: 1, words: content.length);

  @override
  Future<List<RunLog>> recentRuns({int limit = 30, String projectId = ''}) async => [];

  /// 默认给一轮历史：验证「重开项目会话还在」
  List<ChatTurn> chatTurns = [
    const ChatTurn(
      id: 't1',
      instruction: '上一轮：把第一章伏笔收了',
      answer: '已经收好两处。',
      stop: '步数保险丝（24 步）',
    ),
  ];

  @override
  Future<List<ChatTurn>> chat(String pid) async => chatTurns;

  @override
  Future<void> clearChat(String pid) async {
    chatTurns = [];
  }

  @override
  Future<Map<String, dynamic>> usage({int days = 0, String projectId = ''}) async => {
        'days': days,
        'total': {'calls': 12, 'inp': 1234, 'outp': 800, 'cached': 300, 'cost': 0.12},
        'by_model': [
          {'provider': 'fake', 'model': 'fake-large', 'calls': 12,
           'inp': 1234, 'outp': 800, 'cached': 300, 'cost': 0.12},
        ],
      };

  Map<String, ModelPref> prefsMap = {
    'fake/fake-large': const ModelPref(ctx: '1m', effort: 'medium'),
  };

  @override
  Future<Map<String, ModelPref>> prefs() async => prefsMap;

  @override
  Future<Map<String, ModelPref>> setModelPref(String ref,
      {String? ctx, String? effort}) async {
    prefsMap = {
      ...prefsMap,
      ref: (prefsMap[ref] ?? const ModelPref())
          .copyWith(ctx: ctx, effort: effort),
    };
    return prefsMap;
  }

  @override
  Future<String> readFile(String path) async =>
      '雨是从后半夜开始下的。\n\n沈砚推开阁楼的门时，木轴发出一声干涩的呻吟。';

  // ---- 厂商编辑相关 ----

  Map<String, dynamic>? lastSaved;
  String? lastKey;

  @override
  Future<Map<String, dynamic>> providersMeta() async => {
        'protocols': [
          {'id': 'openai', 'label': 'OpenAI 兼容'},
          {'id': 'anthropic', 'label': 'Anthropic Messages'},
        ],
        'caps': [
          {'id': 'chat', 'label': '对话', 'hint': '基础'},
          {'id': 'long_form', 'label': '长文写作', 'hint': '写正文'},
        ],
      };

  @override
  Future<Map<String, dynamic>> saveProvider(Map<String, dynamic> spec) async {
    lastSaved = spec;
    return {'ok': true, 'id': spec['id'], 'source': 'custom'};
  }

  @override
  Future<Map<String, dynamic>> saveKey(String id, String key) async {
    lastKey = key;
    return {'ok': true, 'has_key': true};
  }

  @override
  Future<Map<String, dynamic>> remoteModels(String id) async => {
        'ok': true,
        'count': 3,
        'models': [
          {'id': 'fake/alpha'},
          {'id': 'fake/beta'},
          {'id': 'fake-large'}, // 已在厂商里
        ],
      };
}

class ChatFakeClient extends FakeClient {
  // 这组用例要的是「从空会话开始」，把父类的默认历史清掉
  ChatFakeClient() {
    chatTurns = [];
  }

  @override
  Stream<AgentEvent> runAgent({
    required String projectId,
    required String instruction,
    required String model,
    String chapterId = '',
    bool allowDangerous = false,
    int tokenBudget = 0,
    String reasoningEffort = '',
    Map<String, num>? viewport,
  }) async* {
    yield AgentEvent(type: 'thinking', step: 1);
    yield AgentEvent(
      type: 'tool_call',
      step: 1,
      name: 'read_chapter',
      args: {'chapter_id': 'ch001'},
    );
    yield AgentEvent(
      type: 'tool_result',
      step: 1,
      name: 'read_chapter',
      preview: '雨是从后半夜开始下的。',
    );
    // 引擎侧的包装层会在 final 之前落盘，这里照做，验证「答完立刻能读到」
    chatTurns = [
      ...chatTurns,
      ChatTurn(
        id: 't1',
        instruction: instruction,
        answer: '已经把伏笔收了。',
        steps: const [
          ChatStep(type: 'tool_call', name: 'read_chapter', detail: 'chapter_id=ch001'),
        ],
      ),
    ];
    yield AgentEvent(type: 'final', step: 2, content: '已经把伏笔收了。');
  }
}

void main() {
  test('DSML 工具语法不会出现在正文里', () {
    const raw = '开头一段\n<||DSML|| calls>\n'
        '<||DSML|| parameter name="chapter_id">ch012</||DSML|| parameter>\n结尾一段';
    expect(stripToolMarkup(raw), '开头一段\n结尾一段');
  });

  test('首行缩进只处理非空行，已缩进的跳过', () {
    final (out, n) = AppState.indentText('第一段\n\n第二段\n　　已经缩进');
    expect(n, 2);
    expect(out, '　　第一段\n\n　　第二段\n　　已经缩进');
  });

  setUp(() {
    // 桌面尺寸，避免窄屏下三栏挤压触发溢出告警
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.platformDispatcher.views.first.physicalSize =
        const Size(1600, 1000);
    binding.platformDispatcher.views.first.devicePixelRatio = 1.0;
  });

  testWidgets('工作台渲染三栏，章节树可见', (tester) async {
    // 三栏需要足够宽：窄窗口会按设计收起书库栏、收窄面板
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
    await state.openProject('p1');
    await tester.pumpAndSettle();

    expect(find.text('归墟'), findsWidgets);
    expect(find.text('第一章 归墟'), findsWidgets);
    // 右侧 AI 面板（对话式：只有标题和输入框，没有模式切换）
    expect(find.text('Agent'), findsOneWidget);
    expect(find.textContaining('请尽情吩咐在下'), findsOneWidget);
    // 输入框要占得住地方：太矮会让整块面板像"顺手放的小框"
    final field = tester.getSize(find.byType(TextField).last);
    expect(field.height, greaterThanOrEqualTo(90));
    // 那行 Ctrl+Enter 提示已经删掉，别再冒出来
    expect(find.textContaining('Ctrl+Enter 发送'), findsNothing);
    // 面板必须真的占 366px —— 只检查文字存在会漏掉"宽度塌成 0"这种问题
    // 面板在圆角板里，扣掉 1px 边框
    expect(
        tester.getSize(find.byKey(const ValueKey('agent-panel'))).width,
        closeTo(364, 2));
    // 引擎状态
    expect(state.status, EngineStatus.ready);
  });

  testWidgets('打开章节后正文进入编辑器', (tester) async {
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

    await state.openProject('p1');
    await tester.pumpAndSettle();
    await tester.tap(find.text('第一章 归墟').last);
    await tester.pumpAndSettle();

    expect(state.currentChapterId, 'ch001');
    expect(state.editor.text, contains('雨是从后半夜开始下的'));
    expect(state.dirty, isFalse);
  });

  testWidgets('编辑后标记未保存', (tester) async {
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

    await state.openProject('p1');
    await tester.pumpAndSettle();
    await state.openChapter('ch001');
    await tester.pumpAndSettle();

    state.editor.text = '${state.editor.text}\n\n新写的一句。';
    state.markDirty();
    await tester.pump();

    expect(state.dirty, isTrue);
    expect(find.text('未保存'), findsWidgets);
  });

  testWidgets('导航切到模型页并列出厂商', (tester) async {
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

    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();

    expect(find.text('模型厂商'), findsOneWidget);
    // 厂商页改成一屏 master-detail 之后，厂商名会在左栏列表和右侧标题里各出现一次——
    // 这不是重复渲染，是「选中谁」的两个位置。断言「至少列出」而不是「恰好一个」。
    expect(find.text('Fake Cloud'), findsWidgets);
  });

  testWidgets('可以新建自定义厂商并提交', (tester) async {
    final fake = FakeClient();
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
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('添加厂商'));
    await tester.pumpAndSettle();
    expect(find.text('新建厂商'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('provider-id')), 'my-llm');
    await tester.enterText(
        find.byKey(const Key('provider-url')), 'https://api.test/v1');
    await tester.enterText(
        find.byKey(const ValueKey('model-id-0')), 'my-model');
    await tester.pump();

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(fake.lastSaved, isNotNull);
    expect(fake.lastSaved!['id'], 'my-llm');
    expect(fake.lastSaved!['base_url'], 'https://api.test/v1');
    expect((fake.lastSaved!['models'] as List).length, 1);
  });

  testWidgets('缺字段时拒绝提交并提示', (tester) async {
    final fake = FakeClient();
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
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加厂商'));
    await tester.pumpAndSettle();

    // 什么都不填直接保存
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(fake.lastSaved, isNull);
    expect(find.textContaining('id 不能为空'), findsOneWidget);
  });

  testWidgets('从上游获取模型：已存在的标灰，新选的写入厂商', (tester) async {
    final fake = FakeClient();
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
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();

    // 打开厂商选择菜单。
    // 页头工具栏那个入口是「先选厂商」的弹出菜单（按钮带 tooltip，文字会和厂商标题行
    // 里那个同名按钮撞车，所以按 tooltip 定位）；菜单项里的文字是
    // 「<厂商>  ·  <模型数>」，不能按纯厂商名点。
    await tester.tap(find.byTooltip('从上游获取模型'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byType(PopupMenuItem<ProviderInfo>),
      matching: find.textContaining('Fake Cloud'),
    ));
    await tester.pumpAndSettle();

    // 对话框列出 3 个，已有 1 个
    expect(find.text('fake/alpha'), findsOneWidget);
    expect(find.text('fake/beta'), findsOneWidget);
    expect(find.text('已添加'), findsOneWidget);
    expect(find.textContaining('已有 1'), findsOneWidget);

    // 勾两个新的
    await tester.tap(find.text('fake/alpha'));
    await tester.tap(find.text('fake/beta'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2'), findsOneWidget);

    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();

    expect(fake.lastSaved, isNotNull);
    final models = fake.lastSaved!['models'] as List;
    // 原有 1 个 + 新增 2 个
    expect(models.length, 3);
    expect(
      models.map((m) => (m as Map)['api_id']).toList(),
      containsAll(['fake/alpha', 'fake/beta']),
    );
  });

  testWidgets('Agent 步骤流逐条显示工具调用与结果', (tester) async {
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
    await state.openProject('p1');
    await tester.pumpAndSettle();

    state.agentSteps = [
      AgentEvent(type: 'thinking', step: 1),
      AgentEvent(type: 'tool_call', step: 1, name: 'get_setting'),
      AgentEvent(
        type: 'tool_result',
        step: 1,
        name: 'get_setting',
        preview: '# 归墟 前提：民国小镇',
      ),
      AgentEvent(type: 'tool_call', step: 2, name: 'write_chapter',
          args: {'chapter_id': 'ch002', 'content': '正文'}),
      AgentEvent(type: 'final', step: 2, content: '已经补好角色卡。'),
    ];
    state.agentResult = '已经补好角色卡。';
    state.notifyListeners();
    await tester.pumpAndSettle();

    // 工具名翻成中文动作后展示，模型原始 name 不再直接出现在界面上
    expect(find.textContaining('读取设定', findRichText: true), findsOneWidget);
    expect(find.textContaining('写入正文', findRichText: true), findsOneWidget);
    expect(find.textContaining('已经补好角色卡'), findsOneWidget);
  });

  testWidgets('Agent 面板：一句话发送，气泡 / 步骤 / 结论都在', (tester) async {
    final state = AppState(client: ChatFakeClient());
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

    // 模式切换已经去掉
    expect(find.text('单次指令'), findsNothing);
    expect(find.text('多 Agent 写章'), findsNothing);

    await tester.enterText(find.byType(TextField).last, '把第一章的伏笔收一下');
    await tester.tap(find.byTooltip('发送（Ctrl+Enter）'));
    await tester.pumpAndSettle();

    expect(state.agentTurns.length, 1);
    expect(state.agentTurns.last.instruction, '把第一章的伏笔收一下');
    expect(find.textContaining('把第一章的伏笔收一下'), findsWidgets);
    expect(find.textContaining('已经把伏笔收了'), findsWidgets);
    // 历史轮次的执行过程默认折叠：先看到「执行过程 · 1 步」，点开才有步骤细节
    expect(find.textContaining('执行过程 · 1 步'), findsOneWidget);
    // 步骤行是 RichText，普通 find 找不到
    expect(find.textContaining('读取章节', findRichText: true), findsNothing);
    await tester.tap(find.textContaining('执行过程 · 1 步'));
    await tester.pumpAndSettle();
    // 先确认折叠真的被点开了
    expect(find.text('收起'), findsOneWidget);
    expect(find.textContaining('读取章节', findRichText: true), findsOneWidget);

    // 一轮跑完后 _afterAgent 会挂一个 8s 的积分补刷。pumpAndSettle 只等帧不等定时器，
    // 不把它跑完，测试收尾时会因为「A Timer is still pending」整条挂掉。
    await tester.pump(const Duration(seconds: 9));
  });

  testWidgets('模型菜单按厂商分组，点已选模型打开档位设置', (tester) async {
    final fake = FakeClient();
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

    // 打开模型菜单：能看到厂商分组标题
    await tester.tap(find.text('Fake Large').first);
    await tester.pumpAndSettle();
    expect(find.text('选择模型'), findsOneWidget);
    expect(find.text('FAKE CLOUD'), findsOneWidget);

    // 再点当前选中的模型 → 档位设置
    await tester.tap(find.text('Fake Large').last);
    await tester.pumpAndSettle();
    expect(find.text('上下文窗口'), findsOneWidget);
    expect(find.text('推理强度'), findsOneWidget);

    await tester.tap(find.text('300K'));
    await tester.pumpAndSettle();
    // 顶栏也有一个「保存」，弹框里的那个在树里更靠后
    await tester.tap(find.text('保存').last);
    await tester.pumpAndSettle();

    expect(fake.prefsMap['fake/fake-large']!.ctx, '300k');
    expect(state.prefOf('fake/fake-large').ctx, '300k');
  });

  testWidgets('重开项目：历史会话还在', (tester) async {
    final fake = FakeClient();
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

    // 打开项目就把会话拉回来了：不但在状态里，也画在面板上
    expect(state.agentTurns.length, 1);
    expect(find.textContaining('上一轮：把第一章伏笔收了'), findsOneWidget);
    expect(find.textContaining('已经收好两处'), findsOneWidget);
    // 停下的一轮要说明原因，不能悄悄结束
    expect(find.textContaining('本轮因「步数保险丝（24 步）」结束'), findsOneWidget);
  });

  testWidgets('引擎挂掉后 8 秒内状态翻成已断开', (tester) async {
    final fake = FakeClient();
    final state = AppState(client: fake);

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
    expect(state.status, EngineStatus.ready);

    state.startHealthWatch();
    fake.healthy = false;
    await tester.pump(const Duration(seconds: 9));
    await tester.pump();

    expect(state.status, EngineStatus.offline);
    expect(find.textContaining('引擎已断开'), findsOneWidget);

    // 主动收掉周期定时器：测试框架会在 tearDown 之前检查 pending timer
    state.dispose();
  });

  testWidgets('用量条显示累计值，点开后有按模型拆分', (tester) async {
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
    await state.openProject('p1');
    await tester.pumpAndSettle();

    // 底部是累计用量（1.2k），不是最近一次请求
    expect(find.text('1.2k'), findsOneWidget);

    await tester.tap(find.text('1.2k'));
    await tester.pumpAndSettle();

    expect(find.text('用量明细'), findsOneWidget);
    expect(find.text('fake-large'), findsOneWidget);
    expect(find.textContaining('12 次调用'), findsOneWidget);
  });

  // 长任务里输出一直在涨，之前每帧都无条件 `jumpTo(max)`，用户根本没法往上翻。
  // 现在只有"用户自己贴在底部"时才跟随。这条守住那个行为。
  testWidgets('Agent 输出增长时，用户上滑后不被拽回底部', (tester) async {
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
    await state.openProject('p1');
    await tester.pumpAndSettle();

    // 造一段足够长的输出，让列表能滚动
    state.agentRunning = true;
    state.agentResult = List.generate(80, (i) => '第 $i 行：正在写这一章的内容。').join('\n');
    state.notifyListeners();
    // 跑起来后有时长计时器，pumpAndSettle 永远等不到静止
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    final scrollable = find.descendant(
      of: find.byType(AgentPanel),
      matching: find.byType(Scrollable),
    ).first;
    final pos = tester.state<ScrollableState>(scrollable).position;
    expect(pos.maxScrollExtent, greaterThan(200), reason: '内容得够长才谈得上滚动');

    // 用户往上翻
    await tester.drag(scrollable, const Offset(0, 320));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final afterDrag = pos.pixels;
    expect(afterDrag, lessThan(pos.maxScrollExtent - 100), reason: '应该真的翻上去了');

    // 输出继续增长
    state.agentResult = '${state.agentResult}\n'
        '${List.generate(20, (i) => '新增第 $i 行。').join('\n')}';
    state.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));

    expect(pos.pixels, closeTo(afterDrag, 40),
        reason: '用户在读上面的内容，不该被新输出拽回底部');
  });

  // 切书时若不中止上一轮，面板会继续显示上一本的执行过程，
  // 而新指令又因 agentRunning 为 true 被静默丢掉 —— 看起来就像"串台"。
  testWidgets('切项目会中止上一轮还在跑的对话', (tester) async {
    final state = AppState(client: FakeClient());
    addTearDown(state.dispose);
    await state.boot();
    await state.openProject('p1');

    state.agentRunning = true;
    state.agentInstruction = '上一本书的任务';
    state.agentSteps = [AgentEvent(type: 'tool_call', step: 1, name: 'get_setting')];
    state.agentResult = '上一本书的结论';
    state.notifyListeners();

    await state.openProject('p2');

    expect(state.agentRunning, isFalse, reason: '切书必须停掉上一轮的流');
    expect(state.agentSteps, isEmpty, reason: '上一轮的执行过程不能留在新书的面板里');
    expect(state.agentResult, '', reason: '上一轮的结论不能挂在新的书上');
  });
}
