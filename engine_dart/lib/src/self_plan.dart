/// 模型自己写的计划 —— **自我收束的载体**。
///
/// ## 为什么需要它
///
/// 原来的收束全靠外部保险丝：`RunLedger.readStreakLimit` 数「连着读了几次、
/// 同一章读了几次」，到点强行停。实测一次真实运行（截图 2026-11-15）：
/// 9 分 48 秒、入 2074k token，在 ch006 上来回读 11 次、一个字没落，
/// 最后被保险丝掐断 —— 停止原因写的是「这次缺的不是材料，是判断标准」。
///
/// 那句话只说对了一半：**缺的是「这次要做几步」这件事本身**。
/// 模型每轮看到的是一串不断变长的 messages，没有任何东西告诉它
/// 「第 2 步做完了，还剩 2 步」。于是它只能反复读同一章来找安全感。
///
/// 计划把这件事还给它：
/// - `update_plan` 写下 2–4 步（最后一步固定是「给结论」）；
/// - 每完成一步更新一次状态，`describe()` 把进度投影回上下文；
/// - **全部 done 就是收束信号** —— 不是保险丝说停，是它自己看到没有下一步了。
///
/// 外部保险丝保留，但降级为最后一道网：计划完成后还在调工具，才判空转。
library;

/// 一步。
class PlanStep {
  PlanStep(this.text, this.status);

  final String text;

  /// `todo` / `doing` / `done` / `dropped`
  String status;

  bool get settled => status == 'done' || status == 'dropped';

  String get mark => switch (status) {
        'done' => '✓',
        'doing' => '▸',
        'dropped' => '×',
        _ => '○',
      };

  Map<String, Object?> toJson() => {'text': text, 'status': status};

  static PlanStep? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final text = '${raw['text'] ?? ''}'.trim();
    if (text.isEmpty) return null;
    final s = '${raw['status'] ?? 'todo'}'.trim();
    return PlanStep(text,
        const {'todo', 'doing', 'done', 'dropped'}.contains(s) ? s : 'todo');
  }
}

/// 一份计划。整份替换，不做增量合并 —— 模型每次重写就会重新审视一遍。
class SelfPlan {
  SelfPlan(this.steps);

  final List<PlanStep> steps;

  /// 「计划全部完成」那一刻的工具调用序号。用来判「完成之后还在打转」。
  int settledAtCall = 0;

  bool get isEmpty => steps.isEmpty;

  int get total => steps.length;

  bool get allSettled =>
      steps.isNotEmpty && steps.every((s) => s.settled);

  int get doneCount => steps.where((s) => s.settled).length;

  /// 当前在做的那一步（没有 doing 就取第一个 todo）。
  PlanStep? get current {
    for (final s in steps) {
      if (s.status == 'doing') return s;
    }
    for (final s in steps) {
      if (s.status == 'todo') return s;
    }
    return null;
  }

  /// 投影成给模型看的一段。**只有在有内容时才返回**，空计划不占上下文。
  String board() {
    if (steps.isEmpty) return '';
    final b = StringBuffer('【计划 $doneCount/${steps.length}】');
    final c = current;
    if (c != null) b.write('当前：${c.text}');
    b.writeln();
    for (var i = 0; i < steps.length; i++) {
      final s = steps[i];
      b.writeln('${i + 1}. ${s.mark} ${s.text}');
    }
    if (allSettled) {
      b.write('全部步骤已完成 —— 现在直接给结论，不要再调工具。');
    } else if (c != null) {
      b.write('做完这一步就更新计划，不要回头重读已完成的部分。');
    }
    return b.toString().trimRight();
  }

  /// 写进 `runs/*.jsonl` 的形状（`t: 'plan'` 行）。
  Map<String, Object?> toJson() => {
        'done': doneCount,
        'total': steps.length,
        'settled': allSettled,
        'steps': [for (final s in steps) s.toJson()],
      };

  static SelfPlan? fromJson(Object? raw) {
    if (raw is! List) return null;
    final steps = <PlanStep>[];
    for (final e in raw) {
      final s = PlanStep.fromJson(e);
      if (s != null) steps.add(s);
    }
    return steps.isEmpty ? null : SelfPlan(steps);
  }
}

/// 这次的任务算不算「多步」，值不值得先写计划。
///
/// **不问模型自己觉得难不难** —— 实测（2026-11-15，真网关）：
/// 「把 ch001 和 ch002 各读一遍，然后告诉我有没有断层」这种明显的复合任务，
/// 它 12 秒、2 次工具、0 次计划就答完了。模型对「自己刚才做了几件事」没有感知，
/// 让它自评必然偏低。
///
/// 所以判据放在**指令的字面**上：出现复合动作词，或者点了两个以上章号。
bool planWorthy(String instruction) {
  final t = instruction.trim();
  if (t.length < 6) return false;
  // 一个词就说明「不止一件事」：各 / 分别 / 然后 / 批量 …
  if (RegExp(r'(各|分别|逐个|逐一|全部|每章|多章|然后|接着|随后|再|并且|同时|批量|全书|逐章)')
      .hasMatch(t)) {
    return true;
  }
  // 点了两个以上章号：本身就是两件活
  final hits = RegExp(r'(ch\s*[-_]?\s*\d+|第\s*\d+\s*章)', caseSensitive: false)
      .allMatches(t)
      .length;
  return hits >= 2;
}

/// 开工前的多步提示：把「先写计划」摆到最前面，而不是等它读了三轮才催。
///
/// 与 `stageHint`（按章派活的工作单）互补：那个只在指令点了多个章号时出现，
/// 这个管「只点了一章」和「没点章号但动作是复合的」两种情形 ——
/// 恰恰是最容易走丢的两种。
String multiStepHint() => '【这次是多步任务】指令里有「各 / 分别 / 然后 / 批量」'
    '这类词，说明不止一件事。\n'
    '开工第一件事是 `update_plan` 写下 2–4 步（最后一步写「给结论」），'
    '做完一步更新一步。\n'
    '不写就会在材料里来回翻，最后连自己也说不清到底做完了没有。';

/// 状态填得自相矛盾时给一句纠正。
///
/// 实测（真网关）：模型会把「读两章」标 done、「判断断层」标 doing、
/// 「给结论」也标 done —— 结论明明还没给。这种计划读起来是假的，
/// 后面拿它判收束就会误判（它以为全做完了）。
extension PlanOrderCheck on SelfPlan {
  String? orderProblem() {
    var sawUndone = false;
    for (final s in steps) {
      if (!s.settled) {
        sawUndone = true;
      } else if (sawUndone && s.status == 'done') {
        return '「${s.text}」标了 done，但前面还有没做完的步骤。'
            '状态只能按顺序推进：当前只做一步，做完再标 done。';
      }
    }
    return null;
  }
}
