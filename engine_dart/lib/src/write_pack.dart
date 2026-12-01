/// 写作材料预装：**开工前把「它要自己去查的东西」一次性摆到桌上**。
///
/// 为什么要这一层：实测一次「润色一章」跑了 26 步，其中
/// `read_knowledge` 9 次、`update_plan` 5 次、`read_chapter` 2 次 ——
/// 全是在取程序本来就知道的东西。每次取都要一次往返。
///
/// 但**不能因此把 agent 换掉**。上一版改成"程序编排 + 模型只写字"，
/// 结果写正文那条像个念稿的：该判断的地方它没判断，还把用户整句话
/// 当查询词去搜知识库。这里改回来 —— 材料预装，判断仍归模型。
library;

import 'context.dart';
import 'knowledge.dart';
import 'scaffold.dart';
import 'models.dart';
import 'plot_model.dart';
import 'skills.dart';
import 'store_api.dart';
import 'tools.dart';

/// 预装结果：给模型看的材料 + 执行层需要的定位信息。
class WriteScaffold {
  WriteScaffold({
    required this.pack,
    required this.chapterId,
    required this.existing,
    required this.scope,
    required this.oldText,
    required this.prevTail,
    required this.hits,
    required this.indexText,
    required this.hardRules,
  });

  final ContextPack pack;
  final String chapterId;

  /// 目标章现有正文（空 = 新章）
  final String existing;

  /// all / head / tail / ''（不是改稿）
  final String scope;

  /// 要交给模型改的那一段原文（scope 为空时为空串）
  final String oldText;

  final String prevTail;
  final List<Hit> hits;
  final String indexText;
  final List<String> hardRules;

  /// 面板上「这轮喂了什么」的一行说明。
  String get digest => [
        if (existing.isNotEmpty) '原文 ${existing.length} 字',
        if (prevTail.isNotEmpty) '上章结尾 ${prevTail.length} 字',
        if (hits.isNotEmpty) '知识库 ${hits.length} 段',
        if (hardRules.isNotEmpty) '规矩 ${hardRules.length} 条',
      ].join(' · ');
}

/// 局部改的窗口。取原文这么长一段交给模型改，**替换也按这个长度算**。
const int editWindow = 1200;

/// 装包。`scope` 由调用方从理解层拿到（all/head/tail），不是改稿就传空。
WriteScaffold buildWriteScaffold({
  required StoreApi store,
  required Tools tools,
  required Project book,
  required String instruction,
  required String chapterId,
  String scope = '',
}) {
  final existing =
      chapterId.isEmpty ? '' : store.readChapter(book.id, chapterId);
  final chapter = book.chapter(chapterId);

  final prevTail = _prevTail(store, book, chapterId);
  final kb = KnowledgeBase(store);
  // 检索用**章节主题**，不是用户原话 ——
  // 把「错了，我让你润色是修改第11章…」整句丢进去检索，只会搜出一堆噪声。
  final query = _queryOf(instruction, chapter, book);
  final hits = kb.search(book.id, query, limit: 4, withGlobal: false);
  final indexText = kb.indexBlock(book.id);
  final hardRules = tools.prefs.hardRulesFor(
      book.id, chapterId: chapterId, volume: chapter?.volume ?? 0);

  final (sc, oldText) =
      scope.isEmpty ? ('', '') : _locate(existing, scope);

  // 剧情程式卡：这一章在因果链上的位置。没有程式就是空串，行为与以前一致。
  final plotCard = plotCardFor(store.root, book, chapterId);

  final pack = assemble(
    book,
    task: 'write',
    instruction: plotCard.isEmpty ? instruction : '$plotCard\n\n$instruction',
    chapterId: chapterId,
    // 整章改写要给整章：只发 1200 字却按整章替换，会把 8600 字顶成 1900 字
    chapterText: scope.isEmpty ? '' : oldText,
    previousTail: prevTail,
    knowledge: [
      if (indexText.isNotEmpty) indexText,
      for (final h in hits) '〔${h.label}〕${h.snippet}',
    ],
    hardRules: hardRules,
    skills: SkillStore(store).systemAddon(book.id),
    budget: scope.isEmpty
        ? defaultBudget
        : {
            ...defaultBudget,
            'current_tail':
                scope == 'all' ? (existing.length > 0 ? existing.length + 200 : editWindow) : editWindow,
          },
  );

  return WriteScaffold(
    pack: pack,
    chapterId: chapterId,
    existing: existing,
    scope: sc,
    oldText: oldText,
    prevTail: prevTail,
    hits: hits,
    indexText: indexText,
    hardRules: hardRules,
  );
}

/// 检索词：优先用章标题 + 摘要，指令里点到的专名其次。
/// 一条改稿指令（「不是让你追加」）对检索毫无信息量，不能拿来当 query。
String _queryOf(String instruction, Chapter? chapter, Project book) {
  final parts = <String>[];
  if (chapter != null) {
    parts.add(chapter.title);
    if (chapter.summary.isNotEmpty) {
      parts.add(chapter.summary.length > 60
          ? chapter.summary.substring(0, 60)
          : chapter.summary);
    }
  }
  if (parts.isEmpty) parts.add(book.premise.isNotEmpty ? book.premise : instruction);
  return parts.join(' ');
}

String _prevTail(StoreApi store, Project book, String cid) {
  final order = book.ordered();
  final i = order.indexWhere((c) => c.id == cid);
  if (i <= 0) return '';
  final prev = store.readChapter(book.id, order[i - 1].id);
  if (prev.isEmpty) return '';
  return prev.length <= 600 ? prev : prev.substring(prev.length - 600);
}

/// 局部改的落点。**回退到段落边界** —— 从句子中间切开，
/// 模型会把半句话续成一句新的，拼回去就是病句。
(String, String) _locate(String text, String where) {
  if (text.trim().isEmpty) return ('', '');
  if (where == 'all') return ('all', text.trim());
  final win = editWindow.clamp(0, text.length);
  if (where == 'tail') {
    var start = text.length - win;
    final nl = text.indexOf('\n\n', start);
    if (nl > 0 && nl < text.length - 200) start = nl + 2;
    return ('tail', text.substring(start).trim());
  }
  var end = win;
  final nl = text.lastIndexOf('\n\n', end);
  if (nl > 200) end = nl;
  return ('head', text.substring(0, end).trim());
}

/// 写作任务给哪些工具。
///
/// **底线是「别拿检索当借口反复确认」**：实测多给 search_text，模型会调 18 次
/// 核对原句、26 次工具、18 个往返（2026-11-18）。所以检索类只留 search_text，
/// 且 agent 里对它有每轮 4 次的上限。
///
/// 但**不能一刀切成三件**（写、读一章、记计划）：任务一旦需要读技能包、
/// 写知识库、或在空书上先搭骨架，它就没有工具可用，只能在答复里说
/// 「这个环境里很多工具不可用」（2026-11-19 实拍）。
Set<String> writeRunTools(StoreApi store, String pid) {
  final names = <String>{
    'write_chapter',
    // 连写多章：各章由写作器并发产出。缺了它，模型只会一章一章排队，
    // 还会如实回答「我没有并行写的能力」—— 因为它确实没看到这件工具。
    'write_chapters',
    'read_chapter',
    'read_chapters',
    'update_plan',
    'review_prose',
    'list_skills',
    'read_skill',
    'list_knowledge',
    'read_knowledge',
    'write_knowledge',
    'search_text',
    // 骨架随时可改：用户说「大纲改一下」「再加十章的蓝图」也是写作任务，
    // 没有这件工具它只能干看着。
    'scaffold_book',
    // 剧情程式：用户说「剧情太平」「重排剧情」时得能用。
    // 这两个不是写作工具，是结构工具 —— 缺了它们，写作模式下 agent 只能
    // 一章一章地凭感觉改，改不出曲线。
    'plan_plot',
    'plot_report',
  };
  // 空书：还没有章节，得先能把章节结构落下来
  if (!hasSkeleton(store, pid)) {
    names.addAll({
      'create_chapter',
      'set_chapter_plan',
      'list_outline',
      'get_setting',
      'update_character',
      'add_debt',
    });
  }
  return names;
}
