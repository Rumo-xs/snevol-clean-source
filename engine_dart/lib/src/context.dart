/// 上下文装配：**除了提示词仓库，不碰 IO**（知识库命中、正文由调用方传进来）。
///
/// 提示词本身是唯一例外 —— 它必须来自 `prompts/zh/*.json`，
/// 源码里不留副本（两份必然漂移）。`PromptStore` 自带 mtime 缓存，
/// 500ms 内重复取不会重新扫盘，所以这点 IO 不构成性能问题。
///
/// 为什么强调纯：Python 版的 `assemble()` 直接读 store，于是「想预览一下会喂什么」
/// 只能真跑一遍；而预算是长篇写作的核心参数，改一次要验证一次。纯函数才能单测 + 预览。
///
/// 这一版先覆盖主要分层（前提 / 全书进展 / 卷 / 近章索引 / 角色 / 上一章结尾 /
/// 目标章正文 / 伏笔 / 事实 / 状态 / 知识库）。逐块做字符裁剪，裁了多少也报出来。
library;

import 'models.dart';
import 'prompt_store.dart';

/// 每块的字符预算。与 Python 的 `context.BUDGET` 同口径，改这里就是改策略。
const Map<String, int> defaultBudget = {
  'premise': 260,
  'logline': 420,
  'volume': 260,
  'prior_volumes': 520,
  'recent_chapters': 760,
  'history': 400,
  'characters': 460,
  'prev_tail': 620,
  'current_tail': 700,
  'target_text': 2600,
  'debts': 200,
  'facts': 620,
  'states': 520,
  // 索引（每篇一行摘要）+ 检索命中片段。560 太小，索引一长命中就被挤掉了
  'knowledge': 1200,
  // 外置大脑只进 L0 摘要。L1/L2 一律现取，别把账本灌进每轮上下文。
  'brain': 600,
};

class ContextBlock {
  ContextBlock(this.key, this.label, this.text, this.limit);

  final String key;
  final String label;
  final String text;
  final int limit;

  bool get clipped => text.length >= limit;

  Map<String, Object?> toJson() => {
        'key': key,
        'label': label,
        'chars': text.length,
        'clipped': clipped,
      };
}

class ContextPack {
  ContextPack(this.system, this.blocks);

  final String system;
  final List<ContextBlock> blocks;

  int get chars => blocks.fold(0, (n, b) => n + b.text.length);

  /// 估算 token：中文一个字符≈一个 token 偏保守，这里用 chars/1.6 粗算。
  int get tokens => (chars / 1.6).round();

  List<Map<String, Object?>> toJson() => [for (final b in blocks) b.toJson()];

  /// 拼成要发给模型的正文（user 消息）。
  String get userText => blocks.map((b) => '【${b.label}】\n${b.text}').join('\n\n');
}

String _clip(String text, int limit) {
  final t = text.trim();
  return t.length <= limit ? t : t.substring(0, limit);
}

String _tail(String text, int limit) {
  final t = text.trim();
  return t.length <= limit ? t : t.substring(t.length - limit);
}

/// 装配。`chapterText` / `knowledge` 由调用方提供（保持纯函数）。
ContextPack assemble(
  Project book, {
  String task = 'write',
  String instruction = '',
  String chapterId = '',
  String chapterText = '',
  Map<String, String> priorVolumeSummaries = const {},
  String previousTail = '',
  List<String> knowledge = const [],
  /// 外置大脑的 L0 命中（由调用方从 BrainStore.find 取，纯函数不读 IO）。
  List<String> brain = const [],
  /// 外置大脑的使用说明（来自 prompts/zh/brain.json）。
  String brainGuide = '',
  Map<String, int> budget = defaultBudget,
  List<String> hardRules = const [],
  List<String> history = const [],
  /// 文风锚点（`StyleProfile.promptBlock()`）。放 system，跟写作规矩分开：
  /// 它描述「这本书怎么写」，规矩描述「用户不许怎么写」。
  String styleAnchor = '',
  /// 任务 system 的覆盖值（来自 `prompts/zh/tasks.json` 的 `sys.task.<task>`）。
  /// 传空就用文件末尾那份内置默认 —— 保持 assemble 是纯函数，不在这里读盘。
  String system = '',
  /// 技能包注入块（索引 + 自动加载的正文）。由调用方从 SkillStore 取。
  String skills = '',
  /// 界面尺寸提示（画布有多宽）。放最前面 —— 模型排布局前得先知道空间。
  String uiHint = '',
  /// 常驻资料：用户勾了「常驻」的那些文档的**整篇正文**。
  ///
  /// **单独成块、不截断。** 勾常驻的意思就是"每一轮它都在场"，
  /// 截成开头九百字等于没勾（2026-11-18 用户明确要求全量）。
  /// 也不并进 `knowledge` 列表：那条有 2400 字预算，几万字的规范一进就被
  /// 截掉，还会把检索命中挤没。
  String alwaysText = '',
}) {
  final blocks = <ContextBlock>[];
  if (uiHint.trim().isNotEmpty) {
    blocks.add(ContextBlock('ui', '界面', uiHint.trim(), 200));
  }

  if (book.premise.trim().isNotEmpty) {
    blocks.add(ContextBlock('premise', '全书前提',
        _clip(book.premise, budget['premise']!), budget['premise']!));
  }
  if (book.logline.trim().isNotEmpty && task != 'chat') {
    blocks.add(ContextBlock('logline', '全书进展',
        _clip(book.logline, budget['logline']!), budget['logline']!));
  }

  final current = chapterId.isEmpty ? null : book.chapter(chapterId);
  if (current != null) {
    final vol = book.volumeOf(current.volume);
    if (vol != null && vol.summary.trim().isNotEmpty) {
      blocks.add(ContextBlock('volume', '本卷摘要（${vol.display}）',
          _clip(vol.summary, budget['volume']!), budget['volume']!));
    }
  }
  if (priorVolumeSummaries.isNotEmpty) {
    final text = priorVolumeSummaries.entries.map((e) => '${e.key}：${e.value}').join('\n');
    blocks.add(ContextBlock('prior_volumes', '前情提要（已完结卷）',
        _clip(text, budget['prior_volumes']!), budget['prior_volumes']!));
  }

  // 近章索引：让模型知道"已经写到哪儿了"
  final recent = book.ordered();
  if (recent.isNotEmpty) {
    final idx = recent
        .map((c) => '${c.id} ${c.display}（${c.words}字）${c.summary}')
        .join('\n');
    blocks.add(ContextBlock('recent_chapters', '最近章节',
        _clip(idx, budget['recent_chapters']!), budget['recent_chapters']!));
  }

  // 此前做过的事：给的是**结论**不是原文 —— 原文在对话历史里，塞两遍纯浪费。
  // 这一块是「它记不记得自己做过什么」的答案，见 decision_ledger.dart。
  if (history.isNotEmpty) {
    final text = history.map((h) => '- $h').join('\n');
    blocks.add(ContextBlock('history', '此前做过的事（结论）',
        _clip(text, budget['history']!), budget['history']!));
  }

  // 角色：只带一句话摘要 + 表层欲望。
  // 带上 want 是有意的 —— 剧情要靠「他要什么、什么挡着」推动，
  // 只给身份与性格的话，模型只能写外部事件，那就是模板。
  if (book.characters.isNotEmpty) {
    final text = book.characters.take(12).map((c) {
      final who = '${c.name}${c.role.isEmpty ? '' : '（${c.role}）'}：'
          '${c.desc.isEmpty ? c.identity : c.desc}';
      return c.want.isEmpty ? who : '$who｜想要：${c.want}';
    }).join('\n');
    blocks.add(ContextBlock('characters', '在场角色',
        _clip(text, budget['characters']!), budget['characters']!));
  }

  if (book.facts.isNotEmpty) {
    final text = book.facts.take(20).map((f) => '${f.key}：${f.value}').join('\n');
    blocks.add(ContextBlock('facts', '已确立事实',
        _clip(text, budget['facts']!), budget['facts']!));
  }
  if (book.states.isNotEmpty) {
    final text = book.states
        .take(20)
        .map((s) => '${s.character}${s.location.isEmpty ? '' : '@${s.location}'}'
            '${s.condition.isEmpty ? '' : '：${s.condition}'}')
        .join('\n');
    blocks.add(ContextBlock('states', '角色当前状态',
        _clip(text, budget['states']!), budget['states']!));
  }

  final openDebts = book.openDebts();
  if (openDebts.isNotEmpty) {
    final text = openDebts.map((d) => '${d.name}（${d.planted}埋，计划${d.due}回收）').join('\n');
    blocks.add(ContextBlock('debts', '未回收伏笔',
        _clip(text, budget['debts']!), budget['debts']!));
  }

  // 上一章结尾 / 本章已有正文是「写这一章」专用的。对话场景下它们是噪音：
  // agent 要读会自己 read_chapter，不该每轮都被塞两段原文。
  if (task != 'agent' && previousTail.isNotEmpty) {
    blocks.add(ContextBlock('prev_tail', '上一章结尾',
        _tail(previousTail, budget['prev_tail']!), budget['prev_tail']!));
  }
  if (task != 'agent' && chapterText.isNotEmpty) {
    blocks.add(ContextBlock('current_tail',
        task == 'rewrite' ? '选中片段' : '本章已有正文',
        _tail(chapterText, budget['current_tail']!), budget['current_tail']!));
  }
  if (alwaysText.trim().isNotEmpty) {
    final t = alwaysText.trim();
    // limit 传自身长度：`clipped` 判据据此为 false，界面不会标"被截断"
    blocks.add(ContextBlock('always', '常驻资料（必须遵守 · 全文）', t, t.length));
  }
  if (knowledge.isNotEmpty) {
    final text = knowledge.take(6).join('\n---\n');
    blocks.add(ContextBlock('knowledge', '知识库资料（${knowledge.length} 段）',
        _clip(text, budget['knowledge']!), budget['knowledge']!));
  }
  if (brain.isNotEmpty) {
    final text = brain.take(5).join('\n');
    blocks.add(ContextBlock('brain', '外置大脑·相关摘要（L0）',
        _clip(text, budget['brain']!), budget['brain']!));
  }
  if (instruction.trim().isNotEmpty) {
    blocks.add(ContextBlock('instruction', '这次要做的',
        _clip(instruction, budget['target_text']!), budget['target_text']!));
  }

  final sys = [
    _systemFor(task, system),
    if (brainGuide.trim().isNotEmpty) brainGuide.trim(),
    if (skills.trim().isNotEmpty) skills.trim(),
    if (styleAnchor.trim().isNotEmpty) styleAnchor.trim(),
    if (hardRules.isNotEmpty) _rulesBlock(hardRules),
  ].where((s) => s.trim().isNotEmpty).join('\n\n');
  return ContextPack(sys, blocks);
}

/// 用户立的规矩放 **system**，不放 user 消息的末尾。
///
/// 这是踩过的坑：散文的量远大于指令，指令放在末尾会被稀释 ——
/// 《退潮》那次第 2 章直接把开场重写了一遍，就是「本章必写」写在最后被淹掉了。
/// 长期约束属于 system，本轮任务属于 user，两者不能混。
String _rulesBlock(List<String> rules) {
  const limit = 600;
  final buf = StringBuffer('【写作规矩】用户此前明确提过，必须遵守：');
  var used = 0;
  for (final r in rules) {
    final line = '\n- $r';
    if (used + line.length > limit) break;
    buf.write(line);
    used += line.length;
  }
  return buf.toString();
}

String _systemFor(String task, [String override = '']) {
  if (override.trim().isNotEmpty) return override;
  // 带工具的 agent 自己已经有 sys.agent（讲工具和规矩），**不能再叠一层任务描述**：
  // 「只输出正文，不要解释」和「你能调工具、该干什么干什么」摆在一起，
  // 模型的行为就会散 —— 用户让它整理资料，它回一段正文。
  if (task == 'agent') return '';
  final ps = PromptStore.instance;
  try {
    return ps.get('sys.task.$task');
  } on PromptMissing {
    // 没为这个任务单独写就用通用那条；两条都没有就让它抛出去，别静默降级
    return ps.get('sys.task.default');
  }
}
