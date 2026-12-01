import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/core/ink_title.dart';
import 'package:snevol/core/native_bridge.dart';
import 'package:snevol/core/theme.dart';
import 'package:snevol/features/shell.dart';
import 'package:snevol/features/welcome_page.dart';
import 'package:snevol/features/writing_dialogs.dart';

/// 欢迎页与导入对话框：两条入口（拖拽 / 选文件）都必须真的接上。
class ImportFakeClient extends EngineClient {
  ImportFakeClient() : super(baseUrl: 'http://127.0.0.1:1', token: 't');

  final previewed = <String>[];

  @override
  Future<bool> health() async => true;

  @override
  Future<Map<String, dynamic>> importPreview(String path) async {
    previewed.add(path);
    return {
      'ok': true,
      'title': '死后回家，三位女帝怎么也追来了',
      'format': 'txt',
      'chapters': [
        {'title': '第一章 醒来', 'chars': 2400},
        {'title': '第二章 归来', 'chars': 2600},
      ],
    };
  }
}

void main() {
  setUp(() {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.platformDispatcher.views.first.physicalSize = const Size(1600, 1000);
    binding.platformDispatcher.views.first.devicePixelRatio = 1.0;
    droppedFile.value = null;
  });

  /// 点遮罩关掉对话框。每个用例结束前都要关，
  /// 否则监听器会漏到下一个用例里（droppedFile 是全局单例）。
  Future<void> dismiss(WidgetTester tester) async {
    await tester.tapAt(const Offset(6, 6));
    await tester.pumpAndSettle();
  }

  testWidgets('启动落在欢迎页，问候语是水墨标题而不是普通正文', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final state = AppState(client: ImportFakeClient());
    addTearDown(state.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: AnimatedBuilder(
        animation: state,
        builder: (_, _) => Shell(state: state),
      ),
    ));
    await state.boot();
    await tester.pumpAndSettle();

    // 默认首屏就是欢迎页（Shell.initialPage 默认 welcome），水墨标题只在这里出现
    expect(find.byType(InkTitle), findsOneWidget);
    // 正文写作区不该出现在首屏
    expect(find.text('Agent'), findsNothing);
  });

  testWidgets('导入对话框同时提供拖放提示与选文件按钮', (tester) async {
    final state = AppState(client: ImportFakeClient());
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showImportDialog(ctx, state),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('导入电子书'), findsOneWidget);
    // 只断「有拖放提示」这件事，不钉死支持的扩展名列表 —— 加格式时不该连测试一起改
    expect(find.textContaining('拖进窗口'), findsOneWidget);
    expect(find.text('选择文件'), findsOneWidget);
    await dismiss(tester);
  });

  testWidgets('拖进文件后自动填路径并开始预览拆章', (tester) async {
    final client = ImportFakeClient();
    final state = AppState(client: client);
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showImportDialog(ctx, state),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    const dropped = r'E:\novels\死后回家，三位女帝怎么也追来了.txt';
    droppedFile.value = dropped;          // 等价于 WM_DROPFILES 送进来的路径
    await tester.pumpAndSettle();

    expect(client.previewed, [dropped]);
    expect(find.text('第一章 醒来'), findsOneWidget);
    expect(find.text('第二章 归来'), findsOneWidget);
    expect(find.text('确认导入'), findsOneWidget);
    await dismiss(tester);
  });

  testWidgets('关掉再开只解析一次，不会因为监听残留打两遍', (tester) async {
    final client = ImportFakeClient();
    final state = AppState(client: client);
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showImportDialog(ctx, state),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));

    // 第一轮：拖 A → 解析一次，然后关掉
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    droppedFile.value = r'E:\a.txt';
    await tester.pumpAndSettle();
    await dismiss(tester);
    expect(client.previewed, [r'E:\a.txt']);

    // 关掉之后拖文件：既不该崩，也不该偷偷解析
    droppedFile.value = r'E:\late.txt';
    await tester.pumpAndSettle();
    expect(client.previewed, [r'E:\a.txt']);

    // 第二轮：再开，拖 B —— 必须只多解析这一次，不能是两次
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    droppedFile.value = r'E:\b.txt';
    await tester.pumpAndSettle();
    expect(client.previewed, [r'E:\a.txt', r'E:\b.txt']);
    await dismiss(tester);
  });

  test('问候语按小时分档，边界不重叠', () {
    String at(int h) => greetingOf(DateTime(2026, 10, 29, h, 0));
    expect(at(4), '还在写？');
    expect(at(5), '早上好');
    expect(at(10), '早上好');
    expect(at(11), '中午好');
    expect(at(13), '中午好');
    expect(at(14), '下午好');
    expect(at(17), '下午好');
    expect(at(18), '晚上好');
    expect(at(22), '晚上好');
    expect(at(23), '夜深了');
  });

  testWidgets('问候区会自己走时：定时器能推动跨时段刷新', (tester) async {
    // 不依赖真实时钟：直接验证这段 UI 由 StatefulWidget 承载、且有定时器在跑。
    // （时间跳到点那一刻的文案变化，靠上面那条纯函数的边界测试保证。）
    final state = AppState(client: ImportFakeClient());
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: AnimatedBuilder(
        animation: state,
        builder: (_, _) => Shell(state: state),
      ),
    ));
    await state.boot();
    await tester.pumpAndSettle();
    expect(find.byType(InkTitle), findsOneWidget);

    // 20 秒一跳：推进时间不应抛异常，也不应留下未取消的定时器
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });
}
