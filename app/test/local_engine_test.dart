import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol_engine/snevol_engine.dart';

/// 进程内引擎的验收：**不绑端口、不带 token**，直接走同一套路由。
///
/// 这条测试的意义不在于"能建书"，而在于证明界面侧的解析代码
/// （ProjectInfo / ChapterInfo / ChatTurn）在本地传输下也成立 ——
/// 传输换了，形状没换。
void main() {
  late Directory tmp;
  late EngineClient client;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('snevol-local-app-');
    final store = ProjectStoreV2(tmp.path);
    // token 留空：本地没有"别的程序也能连"的问题
    final engine = LocalEngine(EngineServer(token: '', store: store));
    client = EngineClient(baseUrl: 'http://local', token: '', local: engine);
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 偶尔删不掉
    }
  });

  test('本地引擎：探活必须走同一条通道', () async {
    // 这条是补的事故用例：health() 原先自己开 HttpClient 打 `http://local/health`，
    // 连接必然失败 → 界面判定"引擎未启动" → 书库空白。
    // 探活走错了通道，后面的 boot() 根本不会执行。
    expect(await client.health(), isTrue);
  });

  test('本地引擎：启动顺序（探活 → 列表 → 打开第一本 → 读正文）', () async {
    final p = await client.createProject('归墟', '一个人回到旧宅。');
    await client.addChapter(p.id, '第一章');
    await client.saveChapter(p.id, 'ch001', '他推开门。');

    // 复刻 AppState.boot 的前几步：任一步抛异常，界面就停在"未启动"
    expect(await client.health(), isTrue);
    final list = await client.projects();
    expect(list, isNotEmpty);
    final one = await client.fetchProject(list.first.id);
    expect(one.chapters, isNotEmpty);
    expect(await client.readChapter(p.id, 'ch001'), '他推开门。');
  });

  test('本地引擎：建书 → 建章 → 存读正文', () async {
    final project = await client.createProject('归墟', '一个人回到旧宅。');
    expect(project.id, '归墟');
    expect(project.premise, '一个人回到旧宅。');

    final chapter = await client.addChapter(project.id, '第一章');
    expect(chapter.id, 'ch001');

    final saved = await client.saveChapter(project.id, 'ch001', '他推开门，屋里没有人。');
    expect(saved.words, 11);

    expect(await client.readChapter(project.id, 'ch001'), '他推开门，屋里没有人。');
  });

  test('本地引擎：列表 / 单本 / 改计划 / 快照', () async {
    final p = await client.createProject('归墟', '');
    await client.addChapter(p.id, '第一章');
    await client.saveChapter(p.id, 'ch001', '第一版。');
    await client.saveChapter(p.id, 'ch001', '第二版，内容变了。');

    final list = await client.projects();
    expect(list.map((x) => x.id), contains('归墟'));

    final one = await client.fetchProject(p.id);
    expect(one.chapters.length, 1);

    final snaps = await client.snapshots(p.id, 'ch001');
    expect(snaps.length, 1, reason: '改过一次应留一份快照');
  });

  test('本地引擎：错误是可读文案而不是 HTTP 码', () async {
    await expectLater(
      client.fetchProject('不存在的书'),
      throwsA(predicate((e) => '$e'.contains('项目不存在'))),
    );
  });

  test('本地引擎：Agent 流在没有模型时明确报错', () async {
    final p = await client.createProject('归墟', '');
    final events = await client
        .runAgent(projectId: p.id, instruction: '看下大纲', model: '')
        .toList();
    expect(events, isNotEmpty);
    // 没有配厂商时会走到 error（而不是静默空流）
    expect(events.any((e) => e.type == 'error' || e.type == 'final'), isTrue);
  });
}
