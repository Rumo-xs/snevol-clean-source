/// 一次运行的**任务台账**：把「一条指令」看成一到几个有限的写作单元。
///
/// ## 为什么需要它
///
/// Agent 通道原来只有一个不断变长的 `messages` 数组 —— **没有「单元」概念**。
/// 于是它不知道「ch043 做完没有」，只能用「再读一遍确认」来获得安全感。
///
/// 实测一条「给 3 章插入肉戏」的指令跑了 **67 轮 / 96 次工具调用**
/// （runs/20261114-175551.jsonl）：
///
/// | 章 | 轮次 | 整章重写 | 读取 | 写进字数 | 成稿 |
/// |---|---|---|---|---|---|
/// | ch043 | 24 轮（轮 8–31） | 6 次 replace | 19 次 | 22,906 | 5,135 |
/// | ch076 | 15 轮 | 3 次 replace + 5 次 append | 18 次 | 28,414 | 6,188 |
/// | ch070 | 12 轮 | 2 次 replace + 2 次 append | 14 次 | 13,795 | 6,464 |
///
/// 三章成稿 17,787 字，主模型自己抄了 70,149 字。**问题不在单步慢，在编排**：
/// 一章被反复重写、同一段被反复读，而「还剩两章没动」这件事从来没人告诉它。
///
/// ## 约束是从哪来的
///
/// 不是新发明的 —— `task_runner.dart` 早就写明白了：
///
/// > 2 次是有意的：第一次带完整上下文写，第二次把「上一版哪里不合格」原样喂回去。
/// > 到第三次往往是上下文本身给错了，再烧 token 也只会得到另一个不合格的版本。
/// > 宁可标红让人看，也不要用「重试到通过」制造假成功。
///
/// 那套约束只活在「写一本书」的长任务通道里。「改 3 章」在**规模上属于任务级**，
/// 却掉进了无约束的即时指令通道 —— 这就是根因。这里把那套约束补上。
///
/// ## 三道闸
///
/// 1. **整章覆盖上限**：同一章 replace 第 3 次仍不满意，说明上下文给错了，
///    不该再生成第 4 个版本。
/// 2. **追加上限**：append 是纯新增（续写一章用得上），但一章续 5 次也说明
///    一开始的目标字数就没定清。
/// 3. **重复读拦截**：同一段字符区间读过就不再重发正文 —— 模型「再读一遍确认」
///    拿不到任何新信息，只多付一份上下文。
/// 4. **打转提醒（不硬停）**：连着读、一个字不写 —— 第 3 次提醒一次
///    （[RunLedger.readNudge]）。**这里不再按次数硬停**：实测 8 次太容易误伤
///    （读 3 章各 3 遍就触顶），而「该不该收」交给模型自己的计划
///    （[RunLedger.planDoneButWorking]）。真正兜底的是步数上限与 token 预算。
///
/// `patch` 永不计入上限：它是定点修补，成本几十字，而且是「只改少量内容」
/// 唯一正确的形态。真正该被卡住的是整章重掷。
///
/// ## 一头一尾：工作单 + 台账
///
/// 光有「上限」只是限流，不是编排 —— 它只能挡住不该做的事，说不出该做什么。
/// 所以两头都补：
/// - 开工前 [stageHint]：把「这次是 3 章、按什么顺序、每章只做两件事」摆到
///   最前面。总量和顺序进上下文，才谈得上「逐章收口」。
/// - 跑到中途 [RunLedger.describe]：把「已经花在各章上的次数 + 还剩几章没动」
///   按固定刻度推给它。前者管方向，后者管进度。
library;

import 'dart:convert';

import 'models.dart';
import 'self_plan.dart';

/// 单章最多被整章覆盖几次。
///
/// 3 比 TaskRunner 的 2 宽一格：这里是人坐在屏幕前边看边说的即时通道，
/// 允许他看完第一版再要一版。但第 4 次一定不是「再写一遍能好」，
/// 而是「判断标准没进上下文」。
const int maxChapterOverwrites = 3;

/// 单章最多追加几次。
const int maxChapterAppends = 4;

/// 一次 `read_chapter` 回多少字（与 `tools.dart` 的 `maxReadChars` 同口径）。
const int ledgerReadPage = 3600;

/// 台账在哪些「工具调用次数」上主动投影一次。
///
/// 只在固定刻度上报，不每轮刷 —— 每轮都提醒等于没提醒。
const List<int> ledgerNudgeAt = [8, 16, 28, 44, 64, 96];

class RunLedger {
  RunLedger({
    this.maxOverwrites = maxChapterOverwrites,
    this.maxAppends = maxChapterAppends,
    this.pageChars = ledgerReadPage,
  });

  final int maxOverwrites;
  final int maxAppends;
  final int pageChars;

  final Map<String, int> _overwrites = {};
  final Map<String, int> _appends = {};
  final Map<String, int> _patches = {};
  final Map<String, List<_Range>> _read = {};

  /// 动过的章，按首次动笔顺序 —— 报进度时用它，不按 id 排，
  /// 「先动哪章」本身就是编排信息。
  final List<String> touched = [];

  /// 模型自己写的计划。**这是收束的载体**，不是装饰：见 `self_plan.dart`。
  ///
  /// 有它时，「该不该收」就只看计划；
  /// 判「该不该停」的第一依据变成「计划是不是全完成了」。
  SelfPlan? plan;

  /// 这一轮已经跑完多少次工具调用。计划完成之后还在涨，就是空转。
  int toolCalls = 0;

  /// 这次是不是多步任务（由指令字面判定，见 `self_plan.dart` 的 [planWorthy]）。
  ///
  /// 为 true 时「该写计划了」的提醒**提前到第 1 次工具调用之后** ——
  /// 等到第 3 次再说，它已经在材料里绕了两圈。
  bool planRequired = false;

  /// 子代理连续空手（没带回可用内容）的次数，按角色分。
  ///
  /// 实测的失败形态：一个子代理连着几次什么都不写，主代理就一次次重新委派，
  /// 每次都干等一轮往返 —— 什么都没推进，钱照烧。计数是为了让主代理
  /// **在第三次之前就知道这条路不通**，自己上手。
  final Map<String, int> subDry = {};
  int subDryTotal = 0;

  void noteDelegate(String agent, {required bool dry}) {
    if (dry) {
      subDry[agent] = (subDry[agent] ?? 0) + 1;
      subDryTotal++;
    } else {
      // 只要有一次带回东西，之前的不顺就不算数了 —— 那是"这次没问到"，
      // 不是"这条路不通"。
      subDry[agent] = 0;
      subDryTotal = 0;
    }
  }

  /// 该不该再让这个角色干活：单角色 2 次、全体 3 次空手就到头。
  bool delegateBlocked(String agent) =>
      (subDry[agent] ?? 0) >= 2 || subDryTotal >= 3;

  /// 第一次空手后的轻提示：再试一次可以，但说清"再空就自己来"。
  ///
  /// 达到阈值时不走这里 —— 调用方应当直接换成 [delegateHint]，
  /// 而不是把「（子代理没有产出）」和新指示粘在一起给人看。
  String? delegateNudge(String agent) {
    if ((subDry[agent] ?? 0) < 1) return null;
    if (delegateBlocked(agent)) return null;
    return '\n\n（$agent 这次没带回可用内容。可以再试一次，'
        '还是空就自己查 —— 别在同一个角色上耗第三次。）';
  }

  /// 挡回时说的话：**给替代做法，不给评价**。
  ///
  /// 主代理要的不是"你失败了"，是"现在该怎么办"。所以这里直接列出
  /// 那个角色本来会用的工具，让它自己顶上。
  String delegateHint(String agent) {
    final n = subDry[agent] ?? 0;
    final alt = switch (agent) {
      'researcher' => '· 批量读：read_chapters(from, count)\n'
          '· 精确定位：grep_knowledge(query)\n'
          '· 大概相关：search_knowledge(query)',
      'editor' => '· 直接 read_chapter 看那一章，把问题写进结论',
      'continuity' => '· get_setting / read_chapters 自己核对时间线与事实',
      _ => '· 用读类工具自己查',
    };
    return '⚠️ $agent 已经连续 $n 次没带回东西（本次合计 $subDryTotal 次空手），'
        '**不再委派**。\n'
        '委派解决不了「没材料」，只会多花一次往返。现在自己来：\n$alt\n'
        '确实缺数据就如实说缺什么，然后按计划收尾 —— 不要继续换着角色试。';
  }

  /// 模型交来一份新计划（整份替换）。
  ///
  /// [toolCalls] 是与它同时刻的计数：计划变成「全部完成」时记下来，
  /// 之后每多一次调用都能算出「完成之后还在动」有多久。
  void setPlan(List<PlanStep> steps, {int toolCalls = 0}) {
    if (steps.isEmpty) return;
    final next = SelfPlan(steps);
    if (next.allSettled) next.settledAtCall = toolCalls;
    plan = next;
  }

  /// 计划已经全部完成，却还在调工具 —— 这才是真正的空转。
  ///
  /// 阈值 4：完成那一刻往往还要落一次库、再拿一次回执。连续 4 次之后还在动，
  /// 说明它不是缺材料，是**不敢收尾**。
  bool get planDoneButWorking =>
      plan != null &&
      plan!.allSettled &&
      plan!.settledAtCall > 0 &&
      toolCalls - plan!.settledAtCall > 4;

  /// 已经动了几手还没有计划 —— 提醒它先把「要做几步」写下来。
  ///
  /// 每 3 次提醒一次，不每轮刷：每轮提醒等于没提醒。
  String? get planNudge {
    if (plan != null && plan!.steps.isNotEmpty) return null;
    // 多步任务：第一次工具调用完就提醒。它此刻正要查的只是其中一步，
    // 这时候说「先写下要做几步」它还听得进去；绕两圈之后只会觉得被催。
    if (planRequired && toolCalls >= 1 && toolCalls <= 2) {
      return '⚠️ 这次是多步任务，但还没有计划。先 update_plan 写下 2–4 步'
          '（最后一步写「给结论」）再继续 —— 你正要查的只是其中一步。';
    }
    // **打转了却没有计划** —— 硬停已经取消，这里就是唯一的出口：
    // 让它把「还差什么才够动手」写下来，而不是继续读第 N 遍。
    if (readStreak >= 4 && readStreak % 2 == 0) {
      return '⚠️ 连着 $readStreak 次只读不写，而且没有计划。\n'
          '先 update_plan 写下 2–3 步（最后一步「给结论」），再按它做 —— '
          '再读一遍不会比现在多出信息，缺的是「够不够动手」这个判断标准。';
    }
    if (toolCalls < 3 || toolCalls % 3 != 0) return null;
    return '⚠️ 已经调了 $toolCalls 次工具、还没写计划。'
        '先 update_plan 写下 2–4 步（最后一步写「给结论」），'
        '再按顺序做 —— 不写计划就会像现在这样，在一章上来回翻。';
  }

  /// 连续读了几次、中间一个字都没写。
  ///
  /// 这是「打转」最直接的信号。实测轮 54–58 连着 `read_chapter` 四次才动笔、
  /// 轮 60–61 又连读两次 —— 每一轮都要背一整套上下文，产出的信息是 0。
  /// 读到第 3 次还没下笔，说明它在「找一句能让自己放心的话」，而不是缺材料。
  int readStreak = 0;

  /// 当前这段连续读里，每一章各被读了几次。写一次就清空。
  ///
  /// 光看 [readStreak] 会误伤通读：把 30 章各读一遍也是「连着读、没写」。
  /// 真正的打转是**在同一章上来回读**（实测 ch043 一章 19 次）。
  final Map<String, int> _streakCount = {};

  /// 当前这段连续读里，被读得最多的那一章读了几次。
  int get streakHotReads =>
      _streakCount.isEmpty ? 0 : _streakCount.values.reduce((a, b) => a > b ? a : b);

  /// 被读得最多的那章的 id（给停止原因用）。
  String get streakHotChapter {
    var best = '';
    var n = 0;
    for (final e in _streakCount.entries) {
      if (e.value > n) {
        n = e.value;
        best = e.key;
      }
    }
    return best;
  }

  /// 本次运行里读了几次。
  int get totalReads => _read.values.fold(0, (a, b) => a + b.length);

  /// 连着读到第 3 次（以及之后每 3 次）时挂一句提醒。
  ///
  /// 为什么和 [allowRead] 的返回值分开：那里返回非 null 表示「这次读整次被拦下，
  /// 正文不发」；这里要的是**放行这次读、只在结果后面挂一句话**。两件事混在一个
  /// 返回值里，就只能二选一 —— 要么拦掉有用的读，要么什么都不说。
  ///
  /// 取 3 而不是 2：翻页连着读两章是正常的（比如要先看上一章结尾），
  /// 第 3 次还没有写，就已经不是在找材料了。
  String? get readNudge {
    if (readStreak < 3 || readStreak % 3 != 0) return null;
    return '⚠️ 这是连着第 $readStreak 次读、中间一个字都没写。'
        '现在缺的不是材料，是决定 —— 要改就直接 mode=patch 指到具体那几句；'
        '这一章已经不用再改了，就进入下一章。';
  }

  int get totalWrites => _sum(_overwrites) + _sum(_appends) + _sum(_patches);

  static int _sum(Map<String, int> m) => m.values.fold<int>(0, (a, b) => a + b);

  int overwritesOf(String cid) => _overwrites[cid] ?? 0;
  int appendsOf(String cid) => _appends[cid] ?? 0;
  int patchesOf(String cid) => _patches[cid] ?? 0;

  void _touch(String cid) {
    if (!touched.contains(cid)) touched.add(cid);
  }

  static String _norm(String mode) => mode.trim().isEmpty ? 'append' : mode.trim();

  /// 落笔前的许可判定。返回 `null` 表示放行，否则是要回给模型的一段话。
  ///
  /// **只判定、不计数** —— 计数交给 [recordWrite]。这不是洁癖：早先把两件事
  /// 揉在一起时，一次「被 replace 护栏挡回去」的尝试也占用了额度，
  /// 结果真正落库的只有 2 次，第 3 次却被判「已经覆盖 3 次」。额度要按
  /// **真正写进正文的次数**算，不按「尝试次数」算。
  String? allowWrite(String cid, String mode) {
    final m = _norm(mode);

    // patch：定点修补，永远放行（成本只有几十字）
    if (m == 'patch') return null;

    if (m == 'replace') {
      final n = _overwrites[cid] ?? 0;
      if (n >= maxOverwrites) {
        return '停。${cid} 在本次运行里已经**整章覆盖 $n 次**了，这是第 ${n + 1} 次 —— '
            '不再执行。\n'
            '第三次以后还不对，几乎总是**判断标准没进上下文**，而不是「再写一版能好」：'
            '同一个输入重掷四次，得到的只是第四个不合格的版本，然后把这一章的字数'
            '来回覆盖，越写越乱。\n'
            '现在先别动笔，回去看一眼再决定，三条路任选：\n'
            '• 只差几处 → mode=patch（old 逐字抄那几句、new 写新文），它不计入上限；\n'
            '• 方向不对 → 用一句话说清「差的是节奏 / 落点 / 还是某段没到位」，'
            '再决定改哪一段；\n'
            '• 其实已经可以了 → 直接进入下一章。回执里的全章字数 + 首尾摘录就是'
            '写进去的证据，不必再读一遍确认。';
      }
      return null;
    }

    // append：续写是正当的，但不能一章续五次 —— 那说明目标字数一开始就没定
    final n = _appends[cid] ?? 0;
    if (n >= maxAppends) {
      return '停。${cid} 在本次运行里已经追加 $n 次了，这是第 ${n + 1} 次 —— 不再执行。\n'
          '一章续这么多次，通常不是「还没写完」，是**一开始没定目标长度**，'
          '于是一段一段往上堆，每堆一次都要付一整套上下文。\n'
          '要接着写，先回答一个问题：这一章打算写到多少字、还差哪一段？'
          '回答清楚后用一次 append 补完差额；只想改已有段落用 mode=patch。';
    }
    return null;
  }

  /// 记一次**真的落进正文**的写入。[landed] 为 false（被护栏挡回、报错）
  /// 时不占额度，也不把这一章算成「动过」。
  void recordWrite(String cid, String mode, {bool landed = true}) {
    if (!landed || cid.isEmpty) return;
    readStreak = 0; // 动了笔就不再算「连着读」
    _streakCount.clear();
    final m = _norm(mode);
    _touch(cid);
    if (m == 'patch') {
      _patches[cid] = (_patches[cid] ?? 0) + 1;
    } else if (m == 'replace') {
      _overwrites[cid] = (_overwrites[cid] ?? 0) + 1;
    } else {
      _appends[cid] = (_appends[cid] ?? 0) + 1;
    }
  }

  /// 判定工具回执是否表示「真的写进去了」。
  ///
  /// tools.dart 的成功回执只有两种开头：`已写入 …` / `已 patch …`；
  /// 失败是 `错误：…` / `拒绝写入：…` / `已拦下…`。用前缀判定比让 Tools 反
  /// 返回结构化结果改动小得多，两边同一处维护。
  static bool landed(String receipt) =>
      receipt.startsWith('已写入') || receipt.startsWith('已 patch');

  /// 读之前的覆盖判定。
  ///
  /// 返回 `null` 表示放行（并登记这段区间），否则返回一段替代正文的话。
  /// 判据是「整个请求区间已被完整覆盖过」—— 只盖一半仍然放行，
  /// 因为那可能是正常的翻页。
  String? allowRead(String cid, int offset) {
    final from = offset < 0 ? 0 : offset;
    final to = from + pageChars;
    final cover = _read.putIfAbsent(cid, () => []);
    for (final r in cover) {
      if (r.from <= from && to <= r.to) {
        // **重复读也要计数**。原来这里直接 return，不涨 readStreak ——
        // 于是「同一段连读 12 次」在台账里是一次连读都没发生，
        // 催计划的判据永远不触发，模型就会一直重试下去。
        readStreak++;
        _streakCount[cid] = (_streakCount[cid] ?? 0) + 1;
        return '（${cid} 的第 $from–$to 字你在本次运行里已经读过，正文没有任何变化，'
            '不再重复发送 —— 再读一遍拿不到新信息，只会多背一份上下文。\n'
            '要改就直接 mode=patch 指到具体那几句；要看别的位置请换 offset。）';
      }
    }
    cover.add(_Range(from, to));
    readStreak++;
    _streakCount[cid] = (_streakCount[cid] ?? 0) + 1;
    return null;
  }

  /// 把台账投影成一段人/模型都能读的进度。
  ///
  /// [pending] 是「本次还该动但还没动过」的章 —— 由调用方算（它才知道章节表），
  /// 因为台账只认「已经发生的事」，不猜「应该发生什么」。
  String describe({List<String> pending = const [], int step = 0}) {
    // 计划永远排在最前面：它是「该不该收」的第一判据，比台账里的次数更重要。
    final planText = plan?.board() ?? '';
    // 只读过、一个字没写也要报 —— 那正是「打转」最常见的形态
    // （实测 96 次调用里 22 次是纯重读，一次都没落笔）。
    if (touched.isEmpty && pending.isEmpty && readStreak < 3 && planText.isEmpty) {
      return '';
    }
    final sb = StringBuffer();
    if (planText.isNotEmpty) {
      sb.writeln(planText);
      sb.writeln();
    }
    sb.writeln('运行台账（第 $step 步）');
    for (final cid in touched) {
      final parts = <String>[];
      final o = overwritesOf(cid);
      final a = appendsOf(cid);
      final p = patchesOf(cid);
      if (o > 0) parts.add('整章覆盖 $o');
      if (a > 0) parts.add('追加 $a');
      if (p > 0) parts.add('patch $p');
      final r = (_read[cid] ?? const []).length;
      final cap = o >= maxOverwrites ? '，**已达覆盖上限**' : '';
      sb.writeln('- $cid：${parts.isEmpty ? '只读过' : parts.join(' / ')}'
          '，读 $r 次$cap');
    }
    for (final cid in pending) {
      sb.writeln('- $cid：还没动');
    }
    if (readStreak >= 3) {
      // 「同一章读了两遍」才值得点名 —— 这是提示，不是拦截。
      final hot = streakHotReads >= 2 && streakHotChapter.isNotEmpty
          ? '（其中 ${streakHotChapter} 读了 $streakHotReads 次）'
          : '';
      sb.writeln('连着读 $readStreak 次、中间一个字都没写$hot —— 缺的不是材料，是决定。');
    }
    if (pending.isNotEmpty) {
      // 一章都还没动的时候别说「已经在动的章用 patch 收尾」—— 那会让它
      // 以为有进度，反而去找「正在动的那一章」。
      sb.writeln('还剩 ${pending.length} 章没动。'
          '${touched.isEmpty ? '按顺序一章一章做完，不要来回读。' : '把力气花在没动的章上，'
              '已经在动的章用 patch 收尾，不要再整章重掷。'}');
    }
    return sb.toString().trimRight();
  }

  Map<String, Object?> toJson() => {
        'touched': touched,
        if (plan != null) 'plan': plan!.toJson(),
        for (final cid in touched)
          cid: {
            'overwrites': overwritesOf(cid),
            'appends': appendsOf(cid),
            'patches': patchesOf(cid),
            'reads': (_read[cid] ?? const []).length,
          },
      };

  String toJsonString() => jsonEncode(toJson());
}

/// 从指令里认出「这次要动哪几章」，按书里的顺序返回章节 id。
///
/// 只认明确写出来的两种形态：`ch043` / `CH-43`，以及 `第43章` / `第43、70、76章` /
/// `第43-45章`。**认不出来就返回空** —— 空表示「这次不是按章派活」，
/// 台账照旧只报已经发生的事，不猜应该发生什么。
///
/// 为什么值得做这层解析：实测那条「3 章」的指令从头到尾没有任何一处告诉模型
/// 「三章里还剩两章没动」。工作单和台账投影都要靠这个集合，否则「还剩 N 章」
/// 这句话永远说不出来。
List<String> chaptersInInstruction(List<Chapter> chapters, String instruction) {
  final text = instruction.trim();
  if (text.isEmpty || chapters.isEmpty) return const [];

  // 章号 → id。章 id 形如 `ch043`，取其中第一段数字当章号；
  // 不含数字的 id 跳过（那就没法从人话里认出来）。
  final byNum = <int, String>{};
  for (final c in chapters) {
    final m = RegExp(r'\d+').firstMatch(c.id);
    if (m == null) continue;
    final n = int.tryParse(m.group(0)!);
    if (n != null) byNum.putIfAbsent(n, () => c.id);
  }
  if (byNum.isEmpty) return const [];

  final found = <String>{};
  void takeNum(int n) {
    final id = byNum[n];
    if (id != null) found.add(id);
  }

  void takeSpan(String raw) {
    // 范围符统一成一个，再按「非数字」切开：`43、70-72` → 43 / 70~72
    final body = raw.replaceAll(RegExp('[-–—~～至到]'), '~');
    for (final part in body.split(RegExp(r'[^0-9~]+'))) {
      if (part.isEmpty) continue;
      final bits = part.split('~');
      final a = int.tryParse(bits.first);
      if (a == null) continue;
      final b = bits.length > 1 ? (int.tryParse(bits[1]) ?? a) : a;
      if (b < a) {
        takeNum(a);
        continue;
      }
      // 一次最多展开 60 章：防一句「第1-9999章」把上下文撑爆
      for (var n = a; n <= b && n - a < 60; n++) {
        takeNum(n);
      }
    }
  }

  for (final m
      in RegExp(r'第\s*([0-9][0-9\s、,，\-–—~～至到和及与]*)\s*章').allMatches(text)) {
    takeSpan(m.group(1) ?? '');
  }
  for (final m
      in RegExp(r'ch\s*[-_]?\s*(\d{1,4})', caseSensitive: false).allMatches(text)) {
    final n = int.tryParse(m.group(1)!);
    if (n != null) takeNum(n);
  }
  return [
    for (final c in chapters)
      if (found.contains(c.id)) c.id
  ];
}

/// 开工前的**工作单**：把「这次动哪几章、按什么顺序、每章只做两件事」摆到最前面。
///
/// 为什么这一步值得花这几十个字：实测那条「给 3 章插入一段」的指令跑了 67 轮，
/// 第 7 轮才开始动笔，而且从头到尾没有一处告诉它「三章里还剩两章没动」。
/// 上限（[maxChapterOverwrites]）只能挡住不该做的事，说不出该做什么 ——
/// 工作单把**总量和顺序**写进上下文，中途的 [RunLedger.describe] 再把
/// **已经花了多少**补上，一头一尾夹住，才叫编排。
String stageHint(List<String> chapters) {
  // 单章不出工作单：那是一句话就能说完的即时活，多一段反而稀释真正的指令。
  if (chapters.length < 2) return '';
  final list = chapters.join(' → ');
  return '【工作单】这次涉及 ${chapters.length} 章：$list。\n'
      '按这个顺序做，一章做完再动下一章。每章只有两种动作：\n'
      '• 只差几处 → mode=patch 指到具体那几句，一次往返直接落库；\n'
      '• 整章重写 → 只传 brief 交给写作模型，一章最多重写一次。\n'
      '要新写 / 续写好几章时，把各章 brief 一次凑齐用 write_chapters 发出去 —— '
      '它并发出稿，主模型只走一轮。\n'
      '落库后不用再读回来确认 —— 回执里有全章字数和首尾摘录。'
      '一章收口就进下一章，全部做完直接给结论。';
}

class _Range {
  _Range(this.from, this.to);
  final int from;
  final int to;
}
