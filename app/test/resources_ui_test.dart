import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/resource_models.dart';
import 'package:snevol/core/theme.dart';
import 'package:snevol/features/shell.dart';

import 'ui_smoke_test.dart' show FakeClient;

/// 知识库 / 技能包的界面测试：只验证装配与交互，不碰真实引擎。
class ResourceFakeClient extends FakeClient {
  int knowledgeSearches = 0;
  int flagsUpdated = 0;

  final docs = <KnowledgeDocInfo>[
    KnowledgeDocInfo(
      id: 'k001',
      title: '北境地理志',
      kind: 'doc',
      scope: 'global',
      scopeRef: '',
      scopeLabel: '全书',
      preview: '冬季长达六个月，墨河结冰可行车马。',
      tags: const ['地理'],
      enabled: true,
      always: true,
      chars: 320,
      chunks: 2,
      source: 'file',
      origin: r'E:\资料\北境.docx',
      updated: 0,
    ),
    KnowledgeDocInfo(
      id: 'k002',
      title: '林知夏小传',
      kind: 'note',
      scope: 'character',
      scopeRef: 'c1',
      scopeLabel: '角色 c1',
      preview: '心内科主治医师，左手腕有旧疤。',
      tags: const [],
      enabled: true,
      always: false,
      chars: 90,
      chunks: 1,
      source: 'agent',
      origin: '',
      updated: 0,
    ),
  ];

  @override
  Future<List<KnowledgeDocInfo>> knowledgeDocs(String pid) async => docs;

  @override
  Future<Map<String, dynamic>> readKnowledgeDoc(String pid, String kid) async => {
        'doc': {'id': kid, 'title': docs.first.title, 'scope_label': '全书'},
        'content': '# 北境\n\n## 气候\n\n冬季长达六个月，墨河结冰可行车马。',
      };

  @override
  Future<void> updateKnowledgeDoc(
          String pid, String kid, Map<String, dynamic> patch) async =>
      flagsUpdated++;

  @override
  Future<Map<String, dynamic>> searchKnowledge(String pid, String query,
          {int topK = 8, String chapterId = '', bool includeDisabled = false}) async {
    knowledgeSearches++;
    return {
      'query': query,
      'scoped': false,
      'hits': [
        {
          'doc_id': 'k001',
          'title': '北境地理志',
          'heading': '北境 / 气候',
          'score': 4.72,
          'chars': 26,
          'snippet': '冬季长达六个月，墨河结冰可行车马。',
          'always': false,
        },
      ],
    };
  }

  @override
  Future<Map<String, dynamic>> knowledgeBlock(String pid,
          {String instruction = '', String chapterId = ''}) async =>
      {
        'text': '以下是用户为本项目提供的设定资料…\n【常驻设定】\n《北境地理志》\n冬季长达六个月。',
        'tokens': 96,
        'hits': [
          {'title': '北境地理志', 'heading': ''},
        ],
      };

  @override
  Future<List<SkillInfo>> skills(String pid) async => [
        SkillInfo(
          slug: 'novel-writing-skill',
          name: '小说文笔规范',
          description: '中文小说写作与 AI 扩写的文笔规范。',
          whenToUse: '任何续写任务',
          version: '1.0',
          enabled: true,
          autoLoad: true,
          files: 13,
          chars: 20695,
          source: r'E:\skills\a.zip',
          warnings: const [],
        ),
      ];

  @override
  Future<Map<String, dynamic>> readSkill(String pid, String slug) async => {
        'skill': {
          'slug': slug,
          'name': '小说文笔规范',
          'description': '中文小说写作与 AI 扩写的文笔规范。',
          'enabled': true,
          'auto_load': true,
          'files': 13,
          'chars': 20695,
          'version': '1.0',
          'warnings': <String>[],
        },
        'frontmatter': {'name': 'novel-writing-skill'},
        'body': '# 规范\n\n每段不超过三句。',
        'files': [
          {'path': 'SKILL.md', 'bytes': 900, 'text': true},
          {'path': 'reference/03-action.md', 'bytes': 400, 'text': true},
        ],
      };

  @override
  Future<SkillInfo> setSkillFlags(String pid, String slug,
      {bool? enabled, bool? autoLoad}) async {
    flagsUpdated++;
    return SkillInfo(
      slug: slug,
      name: '小说文笔规范',
      description: '中文小说写作与 AI 扩写的文笔规范。',
      whenToUse: '任何续写任务',
      version: '1.0',
      enabled: enabled ?? true,
      autoLoad: autoLoad ?? false,
      files: 13,
      chars: 20695,
      source: '',
      warnings: const [],
    );
  }

  @override
  Future<Map<String, dynamic>> skillsPreview(String pid,
          {String instruction = '', String task = 'write'}) async =>
      {
        'picked': [
          {'slug': 'novel-writing-skill', 'name': '小说文笔规范', 'auto_load': true}
        ],
        'addon_chars': 9123,
        'index': '【可用技能包】…',
        'addon': '【技能：小说文笔规范】…',
      };
}

Future<AppState> _boot(WidgetTester tester, ResourceFakeClient fake) async {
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
  return state;
}

void main() {
  setUp(() {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.platformDispatcher.views.first.physicalSize = const Size(1600, 1000);
    binding.platformDispatcher.views.first.devicePixelRatio = 1.0;
  });

  testWidgets('知识库页列出资料，选中后显示详情', (tester) async {
    final fake = ResourceFakeClient();
    await _boot(tester, fake);

    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('知识库'));
    await tester.pumpAndSettle();

    // 弹框标题栏 + 页面都在
    expect(find.text('资料是依据，不是剧情'), findsOneWidget);
    expect(find.text('北境地理志'), findsWidgets);
    expect(find.text('林知夏小传'), findsOneWidget);
    // 统计：2 篇
    expect(find.text('2 篇'), findsOneWidget);

    await tester.tap(find.text('林知夏小传'));
    await tester.pumpAndSettle();

    // AI 整理的资料要有来源标记
    expect(find.text('AI 整理'), findsWidgets);
    // 详情面板：作用域下拉与开关
    expect(find.text('作用域'), findsOneWidget);
    expect(find.text('常驻'), findsWidgets);
  });

  testWidgets('检索测试走同一检索器并渲染命中', (tester) async {
    final fake = ResourceFakeClient();
    await _boot(tester, fake);

    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('知识库'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检索测试'));
    await tester.pumpAndSettle();

    // 左侧列表也有一个筛选框，检索框是右侧面板里的最后一个 TextField
    await tester.enterText(find.byType(TextField).last, '墨河 结冰');
    await tester.tap(find.text('检索'));
    await tester.pumpAndSettle();

    expect(fake.knowledgeSearches, 1);
    expect(find.textContaining('北境地理志'), findsWidgets);
    expect(find.textContaining('相关度 4.72'), findsOneWidget);
  });

  testWidgets('技能页显示技能包并能关掉自动加载', (tester) async {
    final fake = ResourceFakeClient();
    await _boot(tester, fake);

    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('技能包'));
    await tester.pumpAndSettle();

    expect(find.text('小说文笔规范'), findsWidgets);
    expect(find.text('自动'), findsOneWidget);

    // 详情里第二个开关是「自动加载」
    await tester.tap(find.byType(Switch).last);
    await tester.pumpAndSettle();

    expect(fake.flagsUpdated, greaterThan(0));
  });
}
