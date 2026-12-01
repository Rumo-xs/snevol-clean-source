/// Agent 的工具集：模型能自己查设定、改角色卡、记伏笔、写正文。
///
/// 每个工具都直接读写书目录（经由 [StoreApi]），并且**返回一句人话**而不是 JSON ——
/// 这句话会原样回喂给模型，写太啰嗦会吃掉上下文，写太省略模型看不懂。
library;

import 'dart:convert';
import 'dart:io';

import 'brain.dart';
import 'decision_ledger.dart';
import 'agent.dart';
import 'global_knowledge.dart';
import 'image_gen.dart';
import 'illustration_tools.dart';
import 'knowledge.dart';
import 'llm.dart';
import 'plot_check.dart';
import 'plot_engine.dart';
import 'plot_model.dart';
import 'prompt_store.dart';
import 'write_review.dart';
import 'skills.dart';
import 'models.dart';
import 'scaffold.dart';
import 'prefs_ledger.dart';
import 'store_api.dart';
import 'tts.dart';
import 'tts_backend.dart';
import 'tts_store.dart';
import 'tts_voice.dart';

/// **专项工具**：前端面板直接调，主 agent 平时不该看见。
///
/// 依据不是"我觉得它们没用"，是把 `sys.agent` 与 42 个工具名做了一次交叉比对：
/// 这 8 个工具在系统提示里**一次都没出现过** —— 模型不知道什么时候用它们，
/// 留着只是每步多付八百来字的 schema，还给了它"什么都自己干"的错觉。
///
/// 但不删：用户说「给第一章配音」时仍然需要它们能被执行。所以做成**按字面放开**
/// （见 [Tools.surfaceFor]），命中就退回全量，漏判的代价只是"面板里做"。
const Set<String> specialtyTools = {
  'tts_status',
  'tts_cast',
  'tts_synthesize',
  'tts_setup',
  'tts_export',
  'generate_illustration',
  'illustration_ops',
  'text_ops',
};

/// 放开专项工具的字面提示。**只往宽了判**：多给几个 schema 无害，
/// 少给会让模型回一句「这个环境里没有工具」。
const List<String> _specialtyHints = [
  '配音', '有声', '音色', '朗读', '语音', '合成', '音频', '听书', '导出音频',
  '插图', '插画', '配图', '画一张', '画张', '立绘', '封面图',
  '大小写', '全角', '半角', '去空行', '批量替换',
];

class ToolSpec {
  ToolSpec({required this.name, required this.description, required this.schema});

  final String name;
  final String description;
  final Map<String, Object?> schema;

  Map<String, Object?> toJson() => {
        'type': 'function',
        'function': {'name': name, 'description': description, 'parameters': schema},
      };
}

Map<String, Object?> _obj(Map<String, Object?> props, {List<String> required = const []}) => {
      'type': 'object',
      'properties': props,
      'required': required,
    };

Map<String, Object?> _str(String desc) => {'type': 'string', 'description': desc};
Map<String, Object?> _bool(String desc) => {'type': 'boolean', 'description': desc};

Map<String, Object?> _arr(String desc) => {
      'type': 'array',
      'items': {'type': 'string'},
      'description': desc,
    };

class Tools {
  Tools(this.store,
      {PrefsLedger? prefs,
      DecisionLog? decisions,
      this.tts,
      this.images,
      this.llm})
      : prefs = prefs ?? PrefsLedger(store.root),
        decisions = decisions ?? DecisionLog(store.root);

  final StoreApi store;

  /// 有声小说合成。为空说明这次没接上引擎服务（比如单测里只测读写工具）。
  final TtsService? tts;

  /// 正文插图。同样是可空的 —— 单测里不会有 key。
  final ImageGenService? images;

  /// 审稿用。为空时 `review_prose` 会明确报「没接上」，**不静默降级成不审** ——
  /// 不审和审过是两件事，混起来就是"看起来检查过了其实没查"。
  final LlmClient? llm;

  /// 偏好账本：模型在这里读写「用户提过的写法要求」，跨会话累积。
  final PrefsLedger prefs;

  /// 决策台账：它自己做过什么、结论是什么。只读 —— 写入由 runner 收尾时统一做。
  final DecisionLog decisions;

  /// 单次 `read_chapter` 最多回多少字。
  ///
  /// ⚠️ **必须小于 agent 的工具回传上限**（`maxToolChars`，当前 4000）。
  ///
  /// 2026-11-14 的故障链就出在这个不等号上：本值原本是 6000，而
  /// `agent.dart` 把工具结果塞进上下文时按 `maxToolChars=4000` 截断 ——
  /// 于是 4643 字的章节被**腰斩在第 4000 字**，而被截掉的正好是工具自己那句
  /// 「…（还有 N 字，可用 offset=… 继续）」提示。
  ///
  /// 后果是模型看到一个「断在半句话上」的章节，却没有任何截断迹象：
  /// 它认定章节坏了 → `mode=replace` 重写「整章」→ 实际只写出 1000 多字
  /// → 整章被覆盖变短 → 再读、再写…… 实测一章读了 19 次、写了 9 次，
  /// 三章写了 70149 字（最终成稿不到 1/4）。
  ///
  /// 留 400 字余量给「还有 N 字」提示与换行。
  static const int maxReadChars = 3600;

  /// 全部工具名。`specs` 每次调用都重建列表，这里只取名字。
  Set<String> get allToolNames => {for (final t in specs) t.name};

  /// **导演面**：全量减去专项。主 agent 默认拿这一套。
  ///
  /// `update_plan` 要显式补进来：它不是 `specs` 里的一员（那是 agent.dart 的
  /// `_planSpec`，要带动态状态），但**计划板是收束机制** —— 摘掉它，
  /// `sys.agent` 第十一节要求的"先写计划再动手"就无处落地，agent 会退回
  /// 一章一章空转的老路。专项可以摘，收束机制不能摘。
  /// `delegate` / `digest_chapters` 同理：它们也是 agent.dart 里的内置 spec，
  /// 不在 `specs` 里。**这两个是"长任务的两条腿"**（并行参谋、批量摘要），
  /// 摘掉之后 `sys.agent` 第十二节的整节指导就没工具可落 —— 而且不会报错，
  /// agent 只会一章一章地读，看起来"它就是慢"。所以一并显式补进来。
  Set<String> get directorToolNames => allToolNames.difference(specialtyTools)
    ..addAll(const ['update_plan', 'delegate', 'digest_chapters']);

  /// 按指令决定这一轮给哪些工具。
  ///
  /// - 返回 `null` = 全量（探针、测试、以及命中专项词的情况）；
  /// - 返回集合 = 只给这些。
  ///
  /// 「命中就全量」是刻意的：**误判方向必须是安全的那一边**。
  /// 判错了顶多多给八百字 schema；反过来判错，模型连工具都看不到，
  /// 只会回一句「这个环境里很多工具不可用」—— 那比多花 token 糟得多。
  Set<String>? surfaceFor(String instruction) {
    final force = Platform.environment['SNEVOL_TOOL_SURFACE'] ?? '';
    if (force == 'full') return null;
    final t = instruction.toLowerCase();
    for (final w in _specialtyHints) {
      if (t.contains(w)) return null;
    }
    return directorToolNames;
  }

  List<ToolSpec> get specs => [
        ToolSpec(
          name: 'get_setting',
          description: '看全书设定：书名、前提、卷、角色、未回收伏笔。开写前先看一次。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'list_outline',
          description: '列出章节：id、标题、字数、摘要。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'read_chapter',
          description: '读一章正文（可能很长，用 offset 继续）。',
          schema: _obj({'chapter_id': _str('章节 id，如 ch001'), 'offset': _str('起始字符位置，默认 0')},
              required: ['chapter_id']),
        ),
        ToolSpec(
          name: 'read_chapters',
          description: '一次读连续若干章正文（默认 10 章 / 约 ${maxReadChars - 300} 字预算）。\n'
              '**解析长篇时优先用它**：一章一次 read_chapter 会让往返次数翻十倍 ——'
              '30 分钟的解析里有大半时间是在等模型，不是在算。\n'
              '读完这一批再决定下一批，返回值末尾会告诉你下一批的 from。',
          schema: _obj({
            'from': _str('起始章序号，1 起'),
            'count': _str('读几章，默认 10，上限 30'),
            'budget_chars': _str('总字数预算，默认 ${maxReadChars - 300}（就是单次回传上限，'
                '填更大也会被截到这个值）'),
          }, required: ['from']),
        ),
        ToolSpec(
          name: 'plan_plot',
          description:
              '**排剧情程式**：按五步推导（卖点 → 压力阶梯 → 张力曲线 → 程式单元 → 摊章），'
              '产出带因果链的章节节拍，并把 beats 写进章节蓝图。\n'
              '它和 `scaffold_book` 的分工：scaffold 排的是「这一章发生什么事」，'
              'plan_plot 排的是「谁以为他是谁、当着谁的面被打翻」—— 后者才决定读起来爽不爽。\n'
              '**这是重工具**：内部跑 7-10 次模型调用，约 1-3 分钟。只在用户说'
              '「剧情太平」「重排剧情」「节奏没起伏」时调，不要随手调。\n'
              '排完的结果会落盘，之后写正文自动带上「本章程式卡」（落差/误判/代价/见证/钩子）。',
          schema: _obj({
            'chapters': _str('要排几章，默认 10，范围 3-30'),
            'rebuild': _str('已有程式时填 "1" 才重排；不填则复用现有的并只报体检结果'),
            'model': _str('排程式的模型（留空用默认）'),
          }),
        ),
        ToolSpec(
          name: 'plot_report',
          description:
              '看当前剧情程式的体检单：卖点、对手塔、张力曲线（压/爽分值走势）、'
              '每个单元的七环是否齐全、哪一章平淡、哪一章的爽点没蓄力。\n'
              '**用户问「这本书节奏有没有问题」时先看它**，不要凭读几章正文下判断 —— '
              '平淡不是读一章能看出来的，它是曲线上的形状。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'review_prose',
          description:
              '审稿：按「八类病症」出一张退稿单。**写完一章必须调一次**。\n'
              '返回总分（0-10）、最多 6 条问题（每条含：逐字引用的原文位置、病症、'
              '为什么读者会滑走、这一句该怎么改、严重度），以及「如果只能改一处改哪」。\n'
              '**这是诊断不是治疗**：它不改你的正文。看完只改被点名的那几句，'
              '不要整章重写。总分 8 分以上且没有「高」严重度，就可以交付了。',
          schema: _obj({
            'chapter_id': _str('章节 id'),
          }, required: ['chapter_id']),
        ),
        ToolSpec(
          name: 'write_chapter',
          description:
              '写正文。**改已有章节的字句，一律用 patch**。三种 mode：\n'
              '• **patch —— 改一小段（首选）**：old 逐字抄原文里要替换的那几句，'
              'new 写新文。只发这两个片段，几十字就改完，一次往返直接落库，'
              '不经过写作模型。改一个词、改一句台词、把某段描写换掉，都用它。\n'
              '• append —— 在章末接着写（默认）。\n'
              '• replace —— 整章替换。**危险且昂贵**：新文比原文短 40% 以上会被拒绝；'
              '配了「正文写作模型」时，你在这里自己写的 content 会被拦下 —— '
              '因为那段字会被丢弃重写，等于白花。\n'
              '**默认只传 brief，不要自己写 content**：正文由「正文写作模型」产出，'
              'brief 写清这一段要发生什么（场景、谁在场、要推进哪条线、情绪落点、大概多少字）。\n'
              '**写完不必再 read_chapter**：回执已经带「开头/结尾」摘录和全章字数，'
              '据此就能确认写进去了没有。',
          schema: _obj({
            'chapter_id': _str('章节 id'),
            'brief': _str('这一段要写什么：场景 / 在场人物 / 要推进的线 / 情绪落点 / 目标字数'),
            'content': _str('正文。只有自己写的时候才传；改局部请改用 patch 的 new'),
            'mode': _str('patch / append / replace'),
            'old': _str('仅 patch 用：要从原文里替换掉的片段，必须逐字复制且全章唯一'),
            'new': _str('仅 patch 用：替换成的新文字'),
          }, required: ['chapter_id']),
        ),
        ToolSpec(
          name: 'write_chapters',
          description: '**批量写多章正文**（2-5 章），比逐章调用快得多：只占一次主模型往返，'
              '各章的正文由写作模型并发产出。参数 chapters 是 JSON 数组字符串，'
              '每项 {"chapter_id":"ch004","brief":"这一章要写什么"}。'
              '决定连写多章时优先用这个，不要一章一章地调 write_chapter。',
          schema: _obj({
            'chapters': _str('JSON 数组字符串，例如 '
                '[{"chapter_id":"ch004","brief":"..."},{"chapter_id":"ch005","brief":"..."}]'),
          }, required: ['chapters']),
        ),
        ToolSpec(
          name: 'scaffold_book',
          description:
              '**从零建书第一步：一次把骨架落进项目。** 用户要开新书、或这本书还没有章节时用它，'
              '不要用 write_knowledge / create_chapter 一个个建。\n'
              '它做五件事：① 建知识库分组「骨架」并写《全书大纲》《角色卡》《章节蓝图》'
              '《伏笔设计》《角色状态》；② 把 characters 建成角色卡；'
              '③ 按 chapters 建出章节（每章带摘要/登场/时间/地点/叙事任务）；'
              '④ 把 debts 记成伏笔；⑤ 回填 logline/genre。\n'
              '可重入：按标题、章号、角色名覆盖，不会建出第二份。\n'
              '**调用前先问清需求**（题材、主角、想要的感觉、篇幅），一次问完，别一问一答拖五轮。\n'
              '**调用后把骨架摘要给用户确认，确认之前不要写正文。**',
          schema: _obj({
            'logline': _str('一句话故事：谁、想要什么、被什么挡住'),
            'genre': _str('题材，如 玄幻 / 都市 / 悬疑'),
            'audience': _str('受众，如 男频 / 女频 / 全年龄'),
            'themes': {
              'type': 'array',
              'items': {'type': 'string'},
              'description': '主题词，2-4 个',
            },
            'outline': _str('大纲正文（Markdown）：分卷、主线支线、节奏节点、爽点/情绪曲线。'
                '写到能据此排章的程度'),
            'characters': {
              'type': 'array',
              'description': '角色卡。主角与主要配角都要给',
              'items': {
                'type': 'object',
                'properties': {
                  'name': {'type': 'string'},
                  'role': {'type': 'string', 'description': '主角/反派/配角/龙套'},
                  'want': {'type': 'string', 'description': '他想要什么'},
                  'flaw': {'type': 'string', 'description': '缺陷'},
                  'voice': {'type': 'string', 'description': '说话方式'},
                  'relations': {'type': 'string', 'description': '和主角的关系'},
                },
                'required': ['name'],
              },
            },
            'chapters': {
              'type': 'array',
              'description': '章节蓝图，按顺序。前期先给 10-20 章，不要一次排完 300 章',
              'items': {
                'type': 'object',
                'properties': {
                  'no': {'type': 'integer', 'description': '章号，从 1 开始'},
                  'title': {'type': 'string'},
                  'summary': {'type': 'string', 'description': '这一章要发生的事，3-5 句'},
                  'cast': {
                    'type': 'array',
                    'items': {'type': 'string'},
                    'description': '登场角色名',
                  },
                  'time': {'type': 'string', 'description': '时点，如「开篇第 3 天 · 傍晚」'},
                  'place': {'type': 'string', 'description': '场景地点'},
                  'purpose': {'type': 'string', 'description': '这一章的叙事任务'},
                },
                'required': ['no', 'summary'],
              },
            },
            'debts': {
              'type': 'array',
              'description': '伏笔：埋了什么、哪章回收',
              'items': {
                'type': 'object',
                'properties': {
                  'name': {'type': 'string'},
                  'plant': {'type': 'string', 'description': '埋设章节 id 或章号'},
                  'due': {'type': 'string', 'description': '计划回收章节'},
                  'note': {'type': 'string'},
                },
                'required': ['name'],
              },
            },
            'states': {
              'type': 'array',
              'description': '开篇时各角色的状态与位置',
              'items': {
                'type': 'object',
                'properties': {
                  'name': {'type': 'string'},
                  'status': {'type': 'string'},
                  'location': {'type': 'string'},
                },
                'required': ['name'],
              },
            },
          }, required: ['logline', 'chapters']),
        ),
        ToolSpec(
          name: 'search_text',
          description: '在全书里搜一段字，返回出现位置。',
          schema: _obj({'query': _str('要搜的词')}, required: ['query']),
        ),
        ToolSpec(
          name: 'update_character',
          description: '更新或新建角色卡（只改传了的字段）。',
          schema: _obj({
            'name': _str('角色名'),
            'role': _str('主角/配角/反派/龙套'),
            'desc': _str('一句话摘要'),
            'speech': _str('说话方式'),
            'status': _str('当前状态'),
            'location': _str('当前位置'),
          }, required: ['name']),
        ),
        ToolSpec(
          name: 'add_debt',
          description: '记一条伏笔（埋了什么、计划哪章回收）。',
          schema: _obj({
            'name': _str('伏笔名'),
            'planted': _str('埋设章节 id'),
            'due': _str('计划回收章节 id'),
          }, required: ['name']),
        ),
        ToolSpec(
          name: 'resolve_debt',
          description: '把一条伏笔标成已回收。',
          schema: _obj({'name': _str('伏笔名'), 'chapter_id': _str('在哪一章回收')},
              required: ['name']),
        ),
        ToolSpec(
          name: 'set_chapter_plan',
          description: '给一章写计划：视角、在场人物、要回收的伏笔。',
          schema: _obj({
            'chapter_id': _str('章节 id'),
            'pov': _str('视角角色名'),
            'present': _arr('在场角色名'),
            'debts': _arr('本章要回收的伏笔名'),
          }, required: ['chapter_id']),
        ),
        ToolSpec(
          name: 'rename_chapter',
          description: '改**一个**章节的标题（纯元数据，一个字正文都不碰）。'
              '统一命名、修错字、补副标题都用它。',
          schema: _obj({
            'chapter_id': _str('章节 id，如 ch031'),
            'title': _str('新标题，如「第31章」'),
          }, required: ['chapter_id', 'title']),
        ),
        ToolSpec(
          name: 'renumber_chapters',
          description: '把整本书的章节标题**按当前顺序重新编号**（第1章、第2章……），'
              '副标题原样保留。只改标题文字，不动正文。'
              '导入的书常出现「第30章 后面又是 第1章（2）」这种断档，用它一次理顺。',
          schema: _obj({
            'dry_run': _str('传 true 只看会改成什么，不落盘'),
          }),
        ),
        ToolSpec(
          name: 'create_chapter',
          description: '新建一章。',
          schema: _obj({'title': _str('章节标题')}, required: ['title']),
        ),
        ToolSpec(
          name: 'remember_preference',
          description: '记住用户对**写法**的一条要求，之后每一章都生效（跨会话留存）。'
              '用户说「以后别这样」「这段很好，照这个来」「我不想看到…」时调用。'
              '只记写作偏好，不要用它记剧情事实或人物设定（那些走 update_character / add_debt）。',
          schema: _obj({
            'text': _str('要求本身，一句话祈使句，如「不写内心独白，情绪只给动作」'),
            'kind': _str('ban=禁止 / require=必须 / taste=偏好（只影响审阅评分）；拿不准就留空'),
            'scope': _str('生效范围：book（默认，全书）/ volume:2 / chapter:ch012'),
            'evidence': _str('用户原话或哪一章的例子，便于以后追溯'),
          }, required: ['text']),
        ),
        ToolSpec(
          name: 'forget_preference',
          description: '撤销一条之前记下的写作要求（用户改主意时用）。先 list_preferences 拿 id。',
          schema: _obj({'id': _str('偏好 id，如 p003')}, required: ['id']),
        ),
        ToolSpec(
          name: 'list_preferences',
          description: '列出当前生效的写作要求（含 id、类型、范围）。动笔前想确认规矩时看一次。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'list_skills',
          description: '列出这本书装了的技能包（写作方法论）：slug、名称、字数。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'read_skill',
          description: '读技能包里的文件。不给 file 就读 SKILL.md；'
              '**量化指标、档位表、四段式这些都在附件里，必须指定 file 才读得到**。'
              '不给 slug 但给了 file 时，把所有包里的同名文件都读出来。',
          schema: _obj({
            'slug': _str('技能包 slug，如 adult-novel-writing'),
            'file': _str('包内相对路径，如 01_量化指标速查.md；留空读 SKILL.md'),
          }),
        ),
        ToolSpec(
          name: 'list_knowledge',
          description: '列出这本书的知识库条目：id、标题、字数、是否每次写作都注入。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'search_knowledge',
          description: '在知识库里检索（用户放的设定依据：世界观、人物小传、参考资料）。',
          schema: _obj({'query': _str('关键词')}, required: ['query']),
        ),
        ToolSpec(
          name: 'list_agent_runs',
          description: '列出**没跑完**的历史任务（中断/被杀的那些）。'
              '用户说"继续上次那个"时先调这个，找到对应那条再 read_agent_run。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'read_agent_run',
          description: '读某次任务已经做完的部分（每步调了什么工具、结果摘要）。'
              '读完就知道该从哪里接着做，不必重做已完成的。',
          schema: _obj({'run_id': _str('任务 id，例如 20261101-190500')},
              required: ['run_id']),
        ),
        ToolSpec(
          name: 'grep_knowledge',
          description: '在知识库里做**精确子串**查找（不是模糊相关度）。'
              '找具体人名、地名、某个数字/约定用这个；找"大概相关的段落"用 search_knowledge。'
              '返回命中的 资料id:行号｜原文。',
          schema: _obj({'query': _str('要精确匹配的词')}, required: ['query']),
        ),
        ToolSpec(
          name: 'read_knowledge',
          description: '读一篇知识库资料的正文。'
              '`k001` 读本书的；`G001` 读全局库自有的；`~书名/k001` 读别的书共享出来的。'
              '全局条目**读取不需要授权**，直接读。'
              '资料很长时只回前 $maxReadChars 字，末尾会写明还剩多少，用 offset 接着读。',
          schema: _obj({
            'id': _str('资料 id：k001 / G001 / ~书名/k001'),
            'offset': _str('从第几个字开始，默认 0；只在「还有 N 字」时用'),
          }, required: ['id']),
        ),
        ToolSpec(
          name: 'list_global_knowledge',
          description: '列出全局共享知识库（所有项目共用）。只读，不需要授权。'
              '写之前先看这里有没有同名的，避免重复造一份。',
          schema: _obj({}, required: const []),
        ),
        ToolSpec(
          name: 'write_global_knowledge',
          description: '写全局共享知识库（所有项目可见）。**必须经用户授权**：'
              '调用后你只会拿到一张待确认的票，写入**没有发生**。'
              '用户在前端点确认后才真正落库。不要重试、不要改用 write_knowledge 绕。',
          schema: _obj({
            'op': _str('create 新建 / update 修改 / delete 删除'),
            'title': _str('标题'),
            'content': _str('正文（delete 时可空）'),
            'id': _str('update/delete 的目标 id，如 G001'),
          }, required: ['op']),
        ),
        ToolSpec(
          name: 'write_knowledge',
          description: '把整理好的设定写进知识库。不给 id 就是新建；给 id 是改。'
              '**只能改你自己整理的条目**，用户手写或导入的资料会被拒绝 —— 依据不该由模型伪造。'
              'group 可以直接指定分组（组不存在会顺手建）；工作记录一律用 group="memory"。'
              'always=true 表示勾成「常驻」（每轮都会进上下文），只给硬设定用。',
          schema: _obj({
            'title': _str('标题'),
            'content': _str('正文'),
            'id': _str('要更新的资料 id，新建时留空'),
            'group': _str('分组名（可选）。工作记录用 memory'),
            'always': _bool('勾成常驻（每轮都带上）。只给硬设定用'),
          }, required: ['content']),
        ),
        ToolSpec(
          name: 'manage_knowledge_groups',
          description: '管理知识库的分组（界面上那些可折叠的组）。'
              'action=list 看现有分组和每组篇数；create 建一个空组；'
              'assign 把若干资料放进某个组（group 传空串 = 退回未分组）；'
              'rename 改组名（组内资料一起改）；delete 解散分组（资料不删，只退回未分组）。'
              '**只动归类，不碰资料内容**，所以不受 write_knowledge 那条「不许改用户资料」的约束。',
          schema: _obj({
            'action': _str('list / create / assign / rename / delete'),
            'name': _str('分组名（create / rename / delete 用）'),
            'new_name': _str('改名后的新名字（rename 用）'),
            'ids': _arr('要指派的资料 id 列表（assign 用）'),
            'group': _str('目标分组（assign 用；空串 = 退回未分组）'),
          }, required: ['action']),
        ),
        ToolSpec(
          name: 'recall',
          description: '翻回之前的结论：做过什么、当时为什么这么定。'
              '用户问「上次怎么处理的」「之前不是说过吗」「第几章那个改动是谁让做的」时用它，'
              '不要凭印象答。给章节 id（ch012）或关键词（黑账本 / 内心独白 / 林知夏）。',
          schema: _obj({'query': _str('章节 id 或关键词')}, required: ['query']),
        ),
        ToolSpec(
          name: 'brain_tree',
          description: '看外置大脑的目录树（每层带一句话摘要，很便宜）。'
              '不确定大脑里有什么、或要决定搜索范围时先调它；scope 参数就从这里抄。',
          schema: _obj({}),
        ),
        ToolSpec(
          name: 'brain_find',
          description: '在外置大脑里递归检索：先定位目录，再给具体条目（L0 摘要 + novel:// 地址）。'
              '比 search_knowledge 范围大：设定、事实、规矩、做过的结论、写过的经验、会话归档都在。'
              'scope 传 novel:// 的某一段（resources / memory / agent / sessions）可限定范围。'
              '返回结果自带检索轨迹；拿不准就 brain_read 读 L1，真要原文再读 L2。',
          schema: _obj({
            'query': _str('要找什么，关键词或一句描述'),
            'scope': _str('范围，如 resources / memory / agent；留空搜全部'),
            'limit': _str('最多几条，默认 6'),
          }, required: ['query']),
        ),
        ToolSpec(
          name: 'brain_read',
          description: '按 novel:// 地址读外置大脑。level=L0 一句话 / L1 概览（默认）/ L2 原始账本全文。'
              '**先 L1 再决定要不要 L2** —— L2 会把整篇设定或整本账本拉进来。',
          schema: _obj({
            'uri': _str('brain_find / brain_tree 给出的 novel:// 地址'),
            'level': _str('L0 / L1 / L2，默认 L1'),
          }, required: ['uri']),
        ),
        ToolSpec(
          name: 'brain_commit',
          description: '把一条**可复用的经验**写进外置大脑（不是流水账）。'
              '用户明确说「以后/每次都这样写」用 kind=preference；'
              '踩过的坑、下次别这么做用 kind=lesson；某类场景的有效写法用 kind=experience。'
              '写完就常驻，title 要短且能被 brain_find 搜到。不要记「今天写了第几章」这种一次性事实。',
          schema: _obj({
            'kind': _str('experience / preference / lesson / fact'),
            'title': _str('短标题，如「打斗场面不要写招式名」'),
            'content': _str('具体规则或做法，一两句话'),
          }, required: ['kind', 'title', 'content']),
        ),
                ToolSpec(
          name: 'tts_status',
          description: '查看这本书的有声化配置：旁白/角色各用什么音色、语音合成是否可用、'
              '哪一章已经配过音。用户问"能做成有声书吗""配音配到哪了"时先看这里。',
          schema: _obj({}, required: const []),
        ),
        ToolSpec(
          name: 'generate_illustration',
          description:
              '给某一章生成一张插图（文生图），图会存进这本书的 images/ 并返回一个标记。\n'
              '**一次调用要 30–90 秒，且按张计费** —— 只在用户明确要插图、或这一段的画面值得画时才调；'
              '同一章不要连刷三张。\n'
              'prompt 写**画面**：谁在场、穿什么、在哪、什么光、什么构图、什么镜头。'
              '不要写"很有画面感""很震撼"这类评价词 —— 模型只能画名词和形容词，评价词一律当噪音。\n'
              '拿到返回后，把 `![标题](images/xxx.png)` **单独一行**贴在那一章合适位置（段落之间），'
              '不要贴进对话正文里。',
          schema: _obj({
            'prompt': _str('画面描述：主体 / 环境 / 光线 / 构图'),
            'chapter_id': _str('为哪一章生成，用于命名与归档，如 ch002'),
            'size': _str('1K / 1.5K / 2K，默认 2K'),
            'model': _str('可选：指定生图模型 id，不填用第一个可用模型'),
          }, required: ['prompt']),
        ),
        ToolSpec(
          name: 'illustration_ops',
          description:
              '管理某一章的插图（书里的 images/ 图片库 + 正文里的插图标记）。四种 action：\n'
              '• list —— 列出这章所有插图（序号、标题、路径、宽度、对齐），改之前先 list。\n'
              '• insert —— 把图片库里的一张插到正文，image_id 用 list 或图片库里的 id；'
              'anchor 是正文里的一句话（逐字抄），会插在那句所在段落之后，不填就插到章末。\n'
              '• layout —— 改第 index 张的宽度(40/60/80/100)与对齐(left/center/right)。\n'
              '• remove —— 从正文移除第 index 张（图片文件保留在库里）。\n'
              '改完不用再读一遍确认，回执会带最终标记。',
          schema: _obj({
            'action': _str('list / insert / layout / remove'),
            'chapter_id': _str('章节 id'),
            'image_id': _str('insert 用：图片库里的 id，如 img002'),
            'index': _str('layout / remove 用：第几张，1 起'),
            'title': _str('insert 用：插图标题'),
            'width': _str('40 / 60 / 80 / 100'),
            'align': _str('left / center / right'),
            'anchor': _str('insert 用：插到这句话所在段落之后'),
          }, required: ['action', 'chapter_id']),
        ),
        ToolSpec(
          name: 'text_ops',
          description:
              '正文的常用排版整理。四种 action：\n'
              '• stats —— 字数 / 段数 / 插图数（写之前想知道规模就用它）。\n'
              '• tight —— 把连续三个以上换行压成一个空行，不动文字。\n'
              '• indent / dedent —— 每段首行加/去两个全角空格缩进。\n'
              '**注意**：这只处理纯文本排版。加粗、字体、图文环绕这类富文本能力当前内核没有，'
              '别用这个工具假装能做到。要改字句用 write_chapter 的 patch。',
          schema: _obj({
            'action': _str('stats / tight / indent / dedent'),
            'chapter_id': _str('章节 id'),
          }, required: ['action', 'chapter_id']),
        ),
        ToolSpec(
          name: 'tts_cast',
          description: '管理角色音色（配音表）。action=list 看每个角色分到什么声音；'
              'action=set 给某个角色换音色（voice 传音色 id，如 anna/claire/david，'
              '不确定就先 list）；action=auto 按性别重新自动分配。'
              '**只改声音，不动正文**。',
          schema: _obj({
            'action': _str('list / set / auto'),
            'character': _str('角色名（set 用）'),
            'voice': _str('音色 id（set 用）'),
            'speed': {'type': 'number', 'description': '语速，0.5–2.0，默认 1.0'},
          }, required: ['action']),
        ),
        ToolSpec(
          name: 'tts_synthesize',
          description: '把正文转成有声（旁白与角色用不同音色，逐句合成后拼成整章）。'
              'scope=chapter 合一章；scope=book 合整本（后台串行，不会把上游打限流）。'
              '**会消耗云 TTS 额度**：只在用户明确要求时调用，别自作主张整本重配。'
              '调用后立刻返回，合成在后台继续；进度用 tts_status 看。',
          schema: _obj({
            'scope': _str('chapter / book，默认 chapter'),
            'chapter_id': _str('scope=chapter 时的章节 id，如 ch003；留空 = 最后一章'),
            'from': {'type': 'integer', 'description': 'scope=book 时从第几章开始（1 起），默认 1'},
            'to': {'type': 'integer', 'description': 'scope=book 时到第几章（含），默认最后一章'},
            'force': {'type': 'boolean', 'description': 'true = 忽略缓存全部重合成'},
          }, required: const []),
        ),
        ToolSpec(
          name: 'tts_setup',
          description: '有声化的**引擎与克隆**配置（跨书生效）。action=show 看当前引擎、可用后端、'
              '克隆音色；action=backend 选全局引擎/模型/音色（如切换到 mimo）；'
              'action=clone_add 用一段本地音频做克隆音色（需要 name 与 path）；'
              'action=clone_remove 删掉一个克隆。改某一本书的角色声音用 tts_cast，不要用这个。',
          schema: _obj({
            'action': _str('show / backend / clone_add / clone_remove'),
            'provider': _str('厂商 id，如 mimo / siliconflow'),
            'model': _str('模型 id，如 mimo-v2.5-tts'),
            'voice': _str('音色 id，如 冰糖 / anna'),
            'prompt': _str('音色设计用的描述（voicedesign 模型）'),
            'name': _str('克隆音色的名字'),
            'path': _str('克隆参考音频的本地路径（mp3/wav/m4a）'),
          }, required: ['action']),
        ),
        ToolSpec(
          name: 'tts_export',
          description: '导出已合成的音频。scope=chapter 导出一章，scope=book 把整本已配好的章节'
              '拼成一个音频文件。返回文件路径。',
          schema: _obj({
            'scope': _str('chapter / book'),
            'chapter_id': _str('scope=chapter 时的章节 id'),
            'format': _str('mp3 / m4a，默认 mp3'),
          }, required: ['scope']),
        ),
      ];


  // ---------------- 剧情程式 ----------------

  /// 排程式。**落盘 + 写进章纲，两件都要做。**
  ///
  /// 只落 JSON 不写章纲 = 用户看不到任何变化；只写章纲不落 JSON = 下次写作拿不到
  /// 程式卡，写手又回到"自由发挥"。这两件事分开做的话，效果都是零。
  Future<String> _planPlot(Project book, String pid, String chapters,
      String rebuild, String model) async {
    final ps = PlotStore(store.root);
    final have = ps.load(pid);
    final want = (int.tryParse(chapters) ?? 10).clamp(3, 30).toInt();
    if (rebuild != '1' && have != null && have.chapters.isNotEmpty) {
      return '这本书已经有剧情程式（${have.digest}），这次没有重排。\n'
          '要重排：plan_plot 带 rebuild=1。只看体检：plot_report。\n'
          '${_plotCurveLine(have)}';
    }
    final client = llm;
    if (client == null) {
      return '错误：没接上模型，排不了剧情程式（引擎启动时没传 llm）。这一步跳过，'
          '不要假装排过。';
    }
    final t0 = DateTime.now().millisecondsSinceEpoch;
    late final PlotBuild build;
    try {
      build = await PlotEngine(llm: client, root: store.root)
          .build(book: book, chapters: want, modelRef: model);
    } catch (e) {
      // 最常见的原因是提示词仓库里没有 plot.json（发布形态要先跑
      // `tool/sync_prompts.py`）。**要说清是哪一层坏的**，不能让模型
      // 以为"剧情已经排过、只是没变化"。
      return '剧情程式没排成（引擎异常）：$e\n'
          '最常见的原因是提示词仓库里没有 plot.json：把 '
          '`engine_dart/prompts/zh/plot.json` 拷进你正在用的提示词目录，'
          '或跑 `python tool/sync_prompts.py` 重新同步。';
    }
    final p = build.program;
    if (p == null) {
      return '剧情程式没排成：${build.error}\n过程：\n${build.trace.join('\n')}';
    }

    var landed = 0;
    final order = book.ordered();
    for (var i = 0; i < order.length && i < want; i++) {
      final ch = book.chapter(order[i].id);
      if (ch == null) continue;
      final beats = p.beatsFor(i + 1);
      if (beats.isEmpty) continue;
      ch.beats = beats;
      final pc = p.chapterAt(i + 1);
      if (pc != null) {
        if (pc.purpose.isNotEmpty) ch.summary = pc.purpose;
        if (ch.title.isEmpty && pc.title.isNotEmpty) ch.title = pc.title;
      }
      landed++;
    }
    if (landed > 0) store.save(book);

    final secs = (DateTime.now().millisecondsSinceEpoch - t0) ~/ 1000;
    return '【剧情生成器】已生成并落盘（${secs}s）。\n'
        '${p.digest}\n'
        '${_plotCurveLine(p)}\n'
        '体检：${build.report.digest}\n'
        '${landed == 0 ? '书里还没有章节，只落了程式，章纲等建好骨架后再摊。' : '已写进 $landed 章的蓝图（每章 beats 带〔环〕标签）。'}\n'
        '推导过程：\n${build.trace.join('\n')}';
  }

  /// 只读体检。**不给建议清单，只给数**：平淡是曲线形状，不是一句评价。
  String _plotReport(String pid) {
    final p = PlotStore(store.root).load(pid);
    if (p == null) {
      return '【剧情生成器·体检】这本书还没有剧情程式。用户说剧情平淡/没起伏时，用 plan_plot 排一份'
          '（约 1-3 分钟），不要凭读几章正文就下判断。';
    }
    final book = store.get(pid);
    final chars = book?.characters ?? const <Character>[];
    final cast = [for (final c in chars) c.name];
    final protagonist =
        [for (final c in chars) if (c.role.contains('主角')) c.name].join();
    final rep = checkProgram(p, cast: cast, protagonist: protagonist);
    final buf = StringBuffer()
      ..writeln('【剧情生成器·体检】${p.digest}')
      ..writeln(_plotCurveLine(p))
      ..writeln('卖点：${p.promise.promise}')
      ..writeln('代价：${p.promise.deficit}')
      ..writeln('对手塔：${p.rungs.map((r) => '${r.level}.${r.who}').join(' → ')}');
    for (final u in p.units.take(6)) {
      buf.writeln('${u.id} ${plotTypeCn[u.type] ?? u.type}（第${u.rung}层·${u.stage}·'
          '${u.chapters}章）缺环：${u.missingRings.isEmpty ? '无' : u.missingRings.map((r) => plotRingCn[r] ?? r).join('/')}');
    }
    final flat = [
      for (final c in p.chapters)
        if (c.rings.length < 3) '第${c.n}章(${c.rings.length}环)'
    ];
    if (flat.isNotEmpty) buf.writeln('环数不足的章：${flat.take(8).join('、')}');
    buf.writeln('体检：${rep.digest}');
    return buf.toString().trimRight();
  }

  String _plotCurveLine(PlotProgram p) {
    if (p.curve.isEmpty) return '曲线：还没排';
    final bars = p.curve
        .map((c) => c.relief >= 8 ? '▲' : (c.pressure >= 8 ? '▼' : '·'))
        .join();
    return '曲线：$bars（▲爽≥8 · ▼压≥8 · ·过渡）';
  }

  // ---------------- 有声小说 ----------------

  TtsService get _tts {
    final t = tts;
    if (t == null) throw StateError('当前引擎没有接上语音合成服务');
    return t;
  }

  String _ttsStatus(Project book) {
    final t = _tts;
    final st = t.status();
    final ff = (st['ffmpeg'] as Map?) ?? const {};
    final cast = t.ensureCast(book.id);
    final buf = StringBuffer();
    buf.writeln(ff['ready'] == true
        ? '有声化：可整章合成（ffmpeg 已就绪）'
        : '有声化：只能逐段合成（找不到 ffmpeg，整章无法拼接）');

    // 引擎：这家有没有密钥，比"配了哪家"更影响能不能跑
    final settings = TtsCatalog.loadSettings();
    final backends = t.backends();
    if (backends.isEmpty) {
      buf.writeln('引擎：没有任何支持语音的厂商声明');
    } else {
      final pick = backends.where((b) => b.providerId == cast.provider).toList();
      final b = pick.isEmpty ? backends.first : pick.first;
      final model = b.model(cast.model);
      buf.writeln('引擎：${b.providerId}（${b.label}）'
          '${b.hasKey ? "已配密钥" : "**缺密钥，合成会失败**"}'
          ' · ${model?.label ?? (cast.model.isEmpty ? "默认模型" : cast.model)}');
      final others = backends.where((x) => x.providerId != b.providerId).map((x) => x.providerId);
      if (others.isNotEmpty) buf.writeln('其他可选引擎：${others.join("、")}');
      if (settings.provider.isEmpty) buf.writeln('全局默认：未设置（按书内 cast 走）');
    }

    buf.writeln('旁白：${cast.narrator.voice.isEmpty ? "未分配" : cast.narrator.voice}'
        '（${cast.narrator.speed}x）');
    if (cast.characters.isEmpty) {
      buf.writeln('角色：还没有分配音色（可用 tts_cast auto 自动分配）');
    } else {
      buf.writeln('角色：${cast.characters.entries.map((e) => "${e.key}→${e.value.voice}").join("，")}');
    }
    final clones = TtsCatalog.clones();
    if (clones.isNotEmpty) {
      buf.writeln('克隆音色：${clones.map((c) => "${c.name}（clone:${c.name}）").join("、")}');
    }

    final bp = t.bookProgress(book.id);
    if (bp["running"] == true) {
      buf.writeln('整本合成中：${bp["done"]}/${bp["total"]} 章'
          '${bp["title"] == null ? "" : "，当前 ${bp["title"]}"}');
    } else if (bp["phase"] == "done" || bp["phase"] == "partial") {
      buf.writeln('上次整本合成：${bp["phase"] == "done" ? "完成" : "部分失败"}'
          '（${bp["done"]}/${bp["total"]} 章，失败 ${bp["failed"] ?? 0}）');
    }

    // 已配过音的章节数：让模型知道"还要不要合"，不用自己一章章查
    var done = 0;
    for (final ch in book.chapters) {
      final m = TtsManifest.load(t.store, book.id, ch.id);
      if (m != null && m.audio.isNotEmpty) done++;
    }
    buf.writeln('章节：${book.chapters.length} 章，已有整章音频 $done 章。');
    buf.writeln('合成 tts_synthesize（scope=book 整本），导出 tts_export，换引擎/克隆 tts_setup。');
    return buf.toString().trim();
  }

  String _ttsCast(Project book, String action, String character, String voice, double speed) {
    final t = _tts;
    final cast = t.ensureCast(book.id);
    switch (action) {
      case 'list':
        final lines = <String>[
          '旁白 → ${cast.narrator.voice}（${cast.narrator.speed}x）',
          '未知角色 → ${cast.unknown.voice}',
          for (final e in cast.characters.entries)
            '${e.key} → ${e.value.voice}（${e.value.speed}x）',
          '可用音色：${t.voicesFor(cast.provider, cast.model).map((v) => '${v.voice}=${v.label}').join('，')}',
        ];
        return lines.join('\n');
      case 'set':
        if (character.isEmpty || voice.isEmpty) return '错误：set 需要 character 与 voice';
        cast.characters[character] =
            VoiceAssignment(voice: voice, speed: speed.clamp(0.5, 2.0));
        t.saveCastFor(book.id, cast.toJson());
        return '已把 $character 的音色设为 $voice（${speed}x）';
      case 'auto':
        t.saveCastFor(book.id, TtsCast(
          provider: cast.provider,
          model: cast.model,
          narrator: cast.narrator,
          unknown: cast.unknown,
        ).toJson());
        final fresh = t.ensureCast(book.id);
        final voices = t.voicesFor(fresh.provider, fresh.model).where((v) => v.voice.isNotEmpty).toList();
        // 清空旧分配再按性别重来，避免"上一次剩下的"混进来
        fresh.characters.clear();
        fresh.autoAssign([
          for (final c in book.characters) if (c.name.trim().isNotEmpty) (c.name.trim(), c.gender)
        ], voices, avoid: {fresh.narrator.voice, fresh.unknown.voice});
        t.saveCastFor(book.id, fresh.toJson());
        return '已按性别自动分配 ${fresh.characters.length} 个角色的音色：'
            '${fresh.characters.entries.map((e) => '${e.key}→${e.value.voice}').join('，')}';
      default:
        return '错误：action 只能是 list / set / auto';
    }
  }

  String _ttsSynth(Project book, String chapterId, bool force, String scope,
      int from, int to) {
    final t = _tts;
    if (scope.trim() == 'book') {
      final r = t.startBook(book.id, from: from, to: to, force: force);
      if (r["ok"] != true) return '没有开始：${r["message"] ?? r["code"]}';
      return '已开始整本合成：${r["first"]} → ${r["last"]}，共 ${r["total"]} 章。'
          '串行执行（同时跑多章会被上游限流），进度用 tts_status 看；'
          '完成后可用 tts_export scope=book 导出成一个文件。';
    }
    final cid = chapterId.trim().isEmpty
        ? (book.ordered().isEmpty ? '' : book.ordered().last.id)
        : chapterId.trim();
    if (cid.isEmpty) return '这本书还没有章节';
    final r = t.startChapter(book.id, cid, force: force);
    if (r["ok"] != true) return '没有开始合成：${r["message"] ?? r["code"]}';
    return '已开始合成 $cid（${r["total"]} 段，约 ${r["chars"]} 字）。'
        '后台继续，正文工具栏上能看到进度；合成完会自动拼成一整章。';
  }

  String _ttsSetup(Map<String, Object?> args) {
    final t = _tts;
    String str(String k) => '${args[k] ?? ''}'.trim();
    final action = str('action').isEmpty ? 'show' : str('action');

    switch (action) {
      case 'show':
        final settings = TtsCatalog.loadSettings();
        final lines = <String>[
          '全局引擎：${settings.provider.isEmpty ? "未设置" : settings.provider}'
              ' / ${settings.model.isEmpty ? "（默认模型）" : settings.model}'
              ' / ${settings.voice.isEmpty ? "（默认音色）" : settings.voice}',
          if (settings.voicePrompt.isNotEmpty) '音色描述：${settings.voicePrompt}',
          '可用后端：',
          for (final b in t.backends())
            '- ${b.providerId}（${b.label}）${b.hasKey ? "已配密钥" : "缺密钥"}：'
                '${b.models.map((m) => "${m.id}[${m.concurrency}并发]").join("、")}',
          '克隆音色：${TtsCatalog.clones().isEmpty ? "无" : TtsCatalog.clones().map((c) => c.name).join("、")}',
        ];
        return lines.join('\n');

      case 'backend':
        final provider = str('provider');
        if (provider.isEmpty) return '错误：backend 需要 provider';
        final backend = t.backends().where((b) => b.providerId == provider).toList();
        if (backend.isEmpty) {
          return '错误：没有这个语音厂商：$provider。可选：'
              '${t.backends().map((b) => b.providerId).join("、")}';
        }
        final b = backend.first;
        if (!b.hasKey) {
          return '没有切换：${b.label} 还没配密钥。请让用户在「设置 → 有声 TTS」里填 key。';
        }
        final model = str('model').isEmpty
            ? (b.models.isEmpty ? '' : b.models.first.id)
            : str('model');
        if (b.model(model) == null) {
          return '错误：${b.label} 没有模型 $model。可选：'
              '${b.models.map((m) => m.id).join("、")}';
        }
        var voice = str('voice');
        if (voice.isEmpty) {
          final m = b.model(model)!;
          voice = m.voices.isEmpty ? '' : m.voices.first.id;
        }
        TtsCatalog.saveSettings(TtsSettings(
          provider: provider,
          model: model,
          voice: voice,
          voicePrompt: str('prompt'),
        ));
        return '已把全局语音引擎设为 $provider / $model / ${voice.isEmpty ? "（默认音色）" : voice}。'
            '已经配过音的书仍按自己的 cast 走；要让它们改用新引擎，'
            '需要在那些书的 tts_cast 里改，或删掉书的 audio/cast.json。';

      case 'clone_add':
        final name = str('name');
        final path = str('path');
        if (name.isEmpty || path.isEmpty) return '错误：clone_add 需要 name 与 path';
        try {
          final c = TtsCatalog.addClone(name, path);
          return '已添加克隆音色「${c.name}」。它在音色里的 id 是 ${c.id}，'
              '可以用 tts_cast set voice=${c.id} 分配给某个角色；'
              '用克隆时整章并发会自动降到 1。';
        } on ArgumentError catch (e) {
          return '添加失败：${e.message}';
        }

      case 'clone_remove':
        final name = str('name');
        if (name.isEmpty) return '错误：clone_remove 需要 name';
        final ok = TtsCatalog.removeClone(name);
        return ok ? '已删除克隆音色「$name」' : '没有这个克隆音色：$name';

      default:
        return '错误：action 只能是 show / backend / clone_add / clone_remove';
    }
  }

  Future<String> _illustrate(
      Project book, String prompt, String chapterId, String size, String model) async {
    final g = images;
    if (g == null) return '生图没接上：这次运行没带图片服务（只测读写时会这样）';
    if (prompt.trim().isEmpty) return '错误：prompt 不能为空，要写画面描述';
    try {
      final shot = await g.generate(
        projectId: book.id,
        model: model.trim(),
        prompt: prompt,
        size: size.trim().isEmpty ? '2K' : size.trim(),
        title: chapterId.trim().isEmpty ? '' : chapterId.trim(),
      );
      return '已生成插图：${shot.file}（${shot.size}，${(shot.ms / 1000).toStringAsFixed(1)}s）。\n'
          '把这一行单独贴进正文合适位置：${shot.markdown}\n'
          '贴完不用再检查，缩略块会自动出现在该行行尾。';
    } on ImageGenError catch (e) {
      return '生图失败：${e.message}${e.hint.isEmpty ? '' : '。建议：${e.hint}'}';
    }
  }

  Future<String> _ttsExport(
      Project book, String scope, String chapterId, String format) async {
    final t = _tts;
    final fmt = format == 'm4a' ? 'm4a' : 'mp3';
    if (scope == 'book') {
      final r = await t.exportBook(book.id, format: fmt);
      if (r['ok'] != true) return '导出失败：${r['message']}';
      final miss = (r['missing'] as List?) ?? const [];
      return '已导出整本：${r['path']}（${r['chapters']} 章'
          '${miss.isEmpty ? '' : '，${miss.length} 章还没配音：${miss.take(5).join('、')}'}）';
    }
    final cid = chapterId.trim();
    if (cid.isEmpty) return '错误：scope=chapter 需要 chapter_id';
    final r = await t.exportChapter(book.id, cid, format: fmt);
    if (r['ok'] != true) return '导出失败：${r['message']}';
    return '已导出 $cid：${r['path']}';
  }

  Character? _character(Project p, String name) {
    final n = name.trim();
    if (n.isEmpty) return null;
    for (final c in p.characters) {
      if (c.name == n || c.aliases.contains(n)) return c;
    }
    return null;
  }

  Debt? _debt(Project p, String name) {
    final n = name.trim();
    for (final d in p.debts) {
      if (d.name == n || d.id == n) return d;
    }
    return null;
  }

  /// 执行一个工具，返回要回喂模型的一句话。
  ///
  /// 是 async 的：导出音频要等 ffmpeg 拼完（一章几秒到几十秒），
  /// 同步实现只能干等，会把整个 agent 循环卡住。
  Future<String> execute(String pid, String name, Map<String, Object?> args) async {
    final book = store.get(pid);
    if (book == null) return '错误：项目不存在';
    String s(String k) => '${args[k] ?? ''}'.trim();

    try {
      switch (name) {
        case 'get_setting':
          final buf = StringBuffer('# ${book.title}\n');
          if (book.premise.isNotEmpty) buf.writeln('前提：${book.premise}');
          if (book.logline.isNotEmpty) buf.writeln('进展：${book.logline}');
          if (book.characters.isNotEmpty) {
            buf.writeln('\n## 角色');
            for (final c in book.characters) {
              buf.writeln('- ${c.name}${c.role.isEmpty ? '' : '（${c.role}）'}：${c.desc}');
            }
          }
          final open = book.openDebts();
          if (open.isNotEmpty) {
            buf.writeln('\n## 未回收伏笔');
            for (final d in open) {
              buf.writeln('- ${d.name}（${d.planted}埋，计划${d.due}）');
            }
          }
          return buf.toString().trim();

        case 'list_outline':
          if (book.chapters.isEmpty) return '还没有章节';
          return book
              .ordered()
              .map((c) => '${c.id} ${c.display} ${c.words}字｜${c.summary.isEmpty ? '（无摘要）' : c.summary}')
              .join('\n');

        case 'read_chapters': {
          // 批量读。解析一部 100 章的书，一章一次 read_chapter 等于 100 次往返；
          // 一次给 10 章就只剩 10 次 —— 这是最直接的提速，而且不改变语义。
          final from = int.tryParse(s('from')) ?? 0;
          if (from <= 0) {
            return '错误：from 是章序号（1 起），不是章节 id';
          }
          final count = (int.tryParse(s('count')) ?? 10).clamp(1, 30);
          // ⚠️ 预算必须落在**单次回传上限之内**（`maxReadChars`）。
          // 原来默认 30000，是上限的 8 倍 —— 每次调用都被 agent 截到 4000 字，
          // 模型要的十章只拿到一章半，还得靠再来一次。默认值现在就取上限，
          // 让它一次就把能给的给完。
          var budget = (int.tryParse(s('budget_chars')) ?? (maxReadChars - 300))
              .clamp(600, maxReadChars - 300);
          final all = book.chapters;
          if (from > all.length) {
            return '错误：这本书只有 ${all.length} 章，from=$from 越界';
          }
          final buf = StringBuffer();
          var done = 0;
          var next = from;
          String? clipped; // 单章超预算时，记下「哪一章、从哪继续」
          for (var i = from - 1; i < all.length && done < count; i++) {
            final ch = all[i];
            final text = store.readChapter(pid, ch.id);
            // 预算用完就停，但**至少给一章** —— 否则单章超预算会让整批读不出来。
            if (done > 0 && text.length > budget) {
              next = i + 1;
              break;
            }
            // 第一章就超预算：给它前 budget 字，然后明确告知「这一章没读完」。
            // 以前是整章塞进去，再由 agent 按 4000 字硬切 —— 那等于说好了给
            // 十章、实际给了半章，而且断在哪儿没有任何提示。
            if (text.length > budget) {
              buf.writeln('${ch.id} ${ch.display}（${text.length} 字，本次只列前 $budget 字）');
              buf.writeln(text.substring(0, budget));
              clipped = '${ch.id} 还剩 ${text.length - budget} 字 → '
                  'read_chapter chapter_id=${ch.id} offset=$budget';
              budget = 0;
              done++;
              next = i + 1;
              break;
            }
            budget -= text.length;
            buf.writeln('${ch.id} ${ch.display}（${text.length} 字）');
            buf.writeln(text);
            buf.writeln();
            done++;
            next = i + 2;
          }
          final rest = all.length - (next - 1);
          return '${buf.toString().trim()}\n'
              '---\n本次 ${done} 章 / 全书 ${all.length} 章。'
              '${clipped ?? ''}'
              '${rest > 0 ? '${clipped == null ? '' : '\n'}还剩 $rest 章，下一批 from=$next。' : '已到最后一章。'}';
        }

        case 'plan_plot':
          return await _planPlot(book, pid, s('chapters'), s('rebuild'), s('model'));

        case 'plot_report':
          return _plotReport(book.id);

        case 'review_prose':
          final rcid = s('chapter_id');
          final rch = book.chapter(rcid);
          if (rch == null) return '错误：找不到章节 $rcid';
          final client = llm;
          if (client == null) return '错误：审稿没接上模型（引擎启动时没传 llm），这一步跳过。';
          final body = store.readChapter(pid, rcid);
          final r = await reviewProse(
            llm: client,
            prompts: PromptStore.instance,
            modelRef: s('model'),
            text: body,
            style: '',
            bookId: pid,
          );
          final verdict = r.score < 0
              ? '审稿单没解析出来（当作没审，不要据此宣布通过）'
              : (r.acceptable
                  ? '判定：${r.score}/10，可以交付'
                  : '判定：${r.score}/10，要改'
                      '${r.topFix.isEmpty ? '' : '；优先改：${r.topFix}'}');
          return '${r.raw}\n\n—— $verdict';

        case 'read_chapter':
          final cid = s('chapter_id');
          final ch = book.chapter(cid);
          if (ch == null) return '错误：找不到章节 $cid';
          final text = store.readChapter(pid, cid);
          final offset = int.tryParse(s('offset')) ?? 0;
          final body = text.length <= offset
              ? ''
              : text.substring(offset, (offset + maxReadChars).clamp(0, text.length));
          final more = text.length - offset - body.length;
          // 头部必须写清「本次显示了多少 / 总共多少」：模型判断章节是否完整
          // 全靠这一行。以前只写总字数，模型会把「看到 3600 字」当成「全章 3600 字」。
          return '${ch.id} ${ch.display}（全章 ${text.length} 字，'
              '本次显示第 $offset–${offset + body.length} 字）\n\n$body'
              '${more > 0 ? '\n…（还有 $more 字，可用 offset=${offset + body.length} 继续）' : ''}';

        case 'write_chapter':
          // 从零建书的第一道门：没有骨架就别动正文。
          // 之前模型会在空项目上直接开写，写出第 1 章却没有大纲、没有角色卡，
          // 后面每章都在补设定 —— 越写越散。
          if (!hasSkeleton(store, pid)) {
            return '拒绝写正文：这本书还没有章节、也没有骨架。\n'
                '→ 先用 scaffold_book 建出大纲 / 角色卡 / 章节蓝图，把摘要给用户确认；\n'
                '→ 用户嫌流程长、要直接写时，也用 scaffold_book（只给 chapters + 极简 logline）'
                '先把章节结构落下来，再回来写。\n'
                '正文只由写作器产出，不该在没有结构的情况下开写。';
          }
          final cid = s('chapter_id');
          final ch = book.chapter(cid);
          if (ch == null) return '错误：找不到章节 $cid';
          final content = '${args['content'] ?? ''}';
          final mode = s('mode').isEmpty ? 'append' : s('mode');
          final old = store.readChapter(pid, cid);

          // ── mode=patch：只换掉一小段，正文不整体重发 ──
          //
          // 这是「只改少量内容」的正确形态。以前只有 append / replace 两种，
          // 改一句台词也得整章重发 —— 一次 4000 字输出，token 全花在重抄上。
          if (mode == 'patch') {
            final oldSnip = '${args['old'] ?? ''}';
            final newSnip = '${args['new'] ?? ''}';
            if (oldSnip.isEmpty) {
              return '错误：patch 需要 old（要被替换的原文片段，逐字复制）';
            }
            final at = old.indexOf(oldSnip);
            if (at < 0) {
              return '错误：原文里找不到 old 片段。先用 read_chapter 取准原文（注意全/半角标点），'
                  '再逐字复制要替换的那几句。';
            }
            if (old.indexOf(oldSnip, at + 1) >= 0) {
              return '错误：old 片段在原文里出现多次，patch 会改错位置。'
                  '请连带前后各一句，让它在全章里唯一。';
            }
            final next = old.replaceRange(at, at + oldSnip.length, newSnip);
            final saved = store.writeChapter(pid, cid, next);
            _invalidateSummaryIfBigChange(store, pid, cid, old, next);
            final from = at - 40 < 0 ? 0 : at - 40;
            final to = (at + newSnip.length + 40).clamp(0, next.length);
            return '已 patch ${saved.id} ${saved.display}：'
                '${oldSnip.length} 字 → ${newSnip.length} 字，全章 ${saved.words} 字。\n'
                '改动处：…${next.substring(from, to).replaceAll('\n', ' ')}…';
          }

          if (content.trim().isEmpty) return '错误：content 为空';

          // ── mode=replace 的护栏 ──
          //
          // 实测故障：模型以为自己拿全了章节（其实读的时候被截断了），
          // 于是用 replace 写「整章」，只写出 1054 字，把 4643 字的章覆盖掉。
          // 之后每次补齐都再覆盖一次，越补越短。
          // 这里直接拒绝「明显只写了一段却声称替换整章」的调用。
          if (mode == 'replace') {
            final oldLen = old.trim().length;
            final newLen = content.trim().length;
            if (oldLen >= 600 && newLen < oldLen * 0.6) {
              return '拒绝写入：本次 content 只有 $newLen 字，而全章现有 $oldLen 字 —— '
                  'replace 会把整章覆盖成这么短，通常说明你只写了其中一段。\n'
                  '→ 只想改其中一处：用 mode=patch（old 抄原文、new 写新文）；\n'
                  '→ 想在末尾接着写：用 mode=append；\n'
                  '→ 确实要整章重写：把全章写全（不少于 $oldLen 字）再调一次。';
            }
          }

          final next = mode == 'replace'
              ? content
              : (old.trim().isEmpty ? content : '$old\n\n$content');
          final saved = store.writeChapter(pid, cid, next);
          _invalidateSummaryIfBigChange(store, pid, cid, old, next);
          // 回执带首尾摘录：模型据此就能确认「写进去的对不对」，
          // 不必再 read_chapter 一遍。实测原先每写一次必跟一次读，
          // 单这一项就占了一次 read 的 2600 字上下文。
          final head = next.length <= 80 ? next : next.substring(0, 80);
          final tail = next.length <= 80 ? '' : next.substring(next.length - 80);
          return '已写入 ${saved.id} ${saved.display}，本次 ${content.length} 字，'
              '全章现有 ${saved.words} 字。\n'
              '开头：${head.replaceAll('\n', ' ')}'
              '${tail.isEmpty ? '' : '\n结尾：${tail.replaceAll('\n', ' ')}'}';

        case 'search_text':
          final q = s('query');
          if (q.isEmpty) return '错误：query 为空';
          final hits = <String>[];
          for (final c in book.ordered()) {
            final text = store.readChapter(pid, c.id);
            var pos = text.indexOf(q);
            while (pos >= 0 && hits.length < 12) {
              final from = pos - 40 < 0 ? 0 : pos - 40;
              final to = (pos + q.length + 40).clamp(0, text.length);
              hits.add('[${c.id} ${c.display}] …${text.substring(from, to).replaceAll('\n', ' ')}…');
              pos = text.indexOf(q, pos + q.length);
            }
            if (hits.length >= 12) break;
          }
          return hits.isEmpty ? '没有找到「$q」' : hits.join('\n');

        case 'update_character':
          final nm = s('name');
          if (nm.isEmpty) return '错误：name 为空';
          var existing = _character(book, nm);
          if (existing == null) {
            final id = _nextId(book.characters.map((c) => c.id), 'c');
            existing = Character(id: id, name: nm, role: s('role').isEmpty ? '配角' : s('role'));
            book.characters.add(existing);
          }
          if (s('role').isNotEmpty) existing.role = s('role');
          if (s('desc').isNotEmpty) existing.desc = s('desc');
          if (s('speech').isNotEmpty) existing.speech = s('speech');
          if (s('status').isNotEmpty) existing.status = s('status');
          if (s('location').isNotEmpty) existing.location = s('location');
          store.save(book);
          return '已更新角色 ${existing.name}';

        case 'remember_preference': {
          final p = prefs.add(
            pid,
            text: s('text'),
            kind: s('kind'),
            scope: s('scope'),
            evidence: s('evidence'),
          );
          if (p == null) return '错误：要记的要求是空的';
          return '已记住 ${p.display}。之后动笔会自动带上这一条，不用再提醒。';
        }

        case 'forget_preference': {
          final id = s('id');
          if (id.isEmpty) return '错误：需要 id';
          return prefs.retire(pid, id)
              ? '已撤销 $id，之后不再生效（记录仍留在账本里）'
              : '错误：找不到生效中的 $id';
        }

        case 'list_preferences': {
          final list = prefs.active(pid);
          if (list.isEmpty) return '还没有记过写作要求。';
          return list.map((p) {
            final ev = p.evidence.isEmpty ? '' : '（依据：${p.evidence}）';
            return '${p.display}$ev';
          }).join('\n');
        }

        case 'list_skills': {
          final items = [
            for (final x in SkillStore(store).list(pid))
              if (x.enabled) x
          ];
          if (items.isEmpty) return '这本书还没有装技能包';
          final sk = SkillStore(store);
          return items.map((x) {
            final fs = sk.filesOf(pid, x.slug);
            return '${x.slug}｜${x.name}｜${x.chars} 字'
                '${x.autoLoad ? '｜自动加载' : ''}\n'
                '  文件：${fs.isEmpty ? '(无)' : fs.join('、')}';
          }).join('\n');
        }

        case 'read_skill': {
          final slug = s('slug');
          if (slug.isEmpty) return '错误：需要 slug';
          final want = s('file').trim();
          try {
            final sk = SkillStore(store);
            final meta = sk.get(pid, slug);
            if (meta == null) return '错误：找不到技能包 $slug';
            final files = sk.filesOf(pid, slug);
            final target = want.isEmpty ? 'SKILL.md' : want;
            if (!files.contains(target)) {
              return '错误：$slug 里没有「$target」。可用文件：\n${files.join('\n')}';
            }
            final text = sk.readFile(pid, slug, target);
            final body = text.length > 12000 ? '${text.substring(0, 12000)}…' : text;
            final others = files.where((f) => f != target).take(24).join('、');
            return '【${meta.name} / $slug / $target】\n$body'
                '${others.isEmpty ? '' : '\n\n（这个包还有：$others）'}';
          } on SkillError catch (e) {
            return '错误：${e.message}';
          }
        }

        case 'list_knowledge': {
          final kb = KnowledgeBase(store, actor: 'agent');
          final docs = kb.listDocs(pid);
          if (docs.isEmpty) return '知识库还是空的';
          return docs.map((d) {
            final flat = kb.readText(pid, d.id).replaceAll(RegExp(r'\s+'), ' ').trim();
            final head = flat.length > 60 ? '${flat.substring(0, 60)}…' : flat;
            return '${d.id}｜${d.title}｜${d.chars} 字'
                '${d.group.isEmpty ? '' : '｜组：${d.group}'}'
                '${d.tags.isEmpty ? '' : '｜标签：${d.tags.join('/')}'}'
                '${d.always ? '｜常驻' : ''}${d.enabled ? '' : '｜已停用'}\n  $head';
          }).join('\n');
        }

        case 'list_agent_runs': {
          final un = AgentRuns(store, pid).unfinished();
          if (un.isEmpty) return '没有未完成的任务';
          final buf = StringBuffer('未完成的任务（最近的在前）：\n');
          for (final r in un) {
            final ins = '${r['instruction']}'.replaceAll(RegExp(r'\s+'), ' ').trim();
            final cut = ins.length > 50 ? '${ins.substring(0, 50)}…' : ins;
            buf.writeln('- ${r['id']}｜已完成 ${r['steps']} 步｜$cut');
          }
          buf.writeln('\n要看某一条做到哪了，调 read_agent_run(run_id)。');
          return buf.toString().trim();
        }

        case 'read_agent_run': {
          final id = s('run_id').trim();
          if (id.isEmpty) return '错误：需要 run_id';
          final rows = AgentRuns(store, pid).read(id);
          if (rows.isEmpty) return '错误：找不到任务 $id';
          final startRow =
              rows.firstWhere((r) => r['t'] == 'start', orElse: () => const {});
          final tools = [
            for (final r in rows)
              if (r['t'] == 'tool') r
          ];
          final buf = StringBuffer(
              '任务 ${startRow['instruction'] ?? ''}\n已完成 ${tools.length} 步：\n');
          for (var i = 0; i < tools.length; i++) {
            final r = tools[i];
            final out = '${r['result'] ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
            final cut = out.length > 120 ? '${out.substring(0, 120)}…' : out;
            buf.writeln('${i + 1}. ${r['name']} → $cut');
          }
          final done = rows.any((r) => r['t'] == 'done');
          final doneRow = rows.lastWhere((r) => r['t'] == 'done',
              orElse: () => const <String, Object?>{});
          final stop = '${doneRow['stop'] ?? ''}'.trim();
          buf.writeln(done
              ? '\n（这次任务是跑完了的${stop.isEmpty ? '' : '，但：$stop'}）'
              : '\n（这次没跑完）从这里接着做，已完成的不要重做。');
          // **被截断的步骤要点名**。旧日志里这些信息和「正常写完」长得一样，
          // 模型读到「ch001 已写入 5219 字」就以为它写完了 —— 实际上它停在 `"别`。
          // **上次的计划**：续跑时最该先看到的东西 —— 它会告诉模型
          // 「那一次打算做几步、做完了几步」，而不是让它从头再摸一遍。
          final planRow = rows.lastWhere((r) => r['t'] == 'plan',
              orElse: () => const <String, Object?>{});
          final plan = planRow['plan'];
          if (plan is Map) {
            final steps = (plan['steps'] as List?) ?? const [];
            buf.writeln('\n上次的计划（${plan['done'] ?? 0}/${plan['total'] ?? 0}）：');
            for (final s in steps) {
              if (s is! Map) continue;
              final st = '${s['status'] ?? ''}';
              final mark = switch (st) {
                'done' => '✓',
                'doing' => '▸',
                'dropped' => '×',
                _ => '○',
              };
              buf.writeln('$mark ${s['text'] ?? ''}');
            }
            if (plan['settled'] != true) buf.writeln('（没做完：从 ▸ 那一步接着做）');
          }
          final cuts = [
            for (final r in rows)
              if (r['t'] == 'cut') r
          ];
          if (cuts.isNotEmpty) {
            buf.writeln('\n⚠️ 有 ${cuts.length} 处输出不完整：');
            for (final r in cuts.take(8)) {
              final where = switch ('${r['where'] ?? ''}') {
                'final' => '最终回答',
                'write_chapter' => '写正文',
                'write_chapters' => '批量写正文',
                final s => s.isEmpty ? '第${r['step']}步' : s,
              };
              buf.writeln('- $where'
                  '${r['chapter'] == null ? '' : ' ${r['chapter']}'}'
                  '：${r['reason'] ?? ''}，停在「${r['tail'] ?? ''}」');
            }
            if (cuts.length > 8) buf.writeln('（还有 ${cuts.length - 8} 处，见运行日志）');
          }
          return buf.toString().trim();
        }

        case 'grep_knowledge': {
          // 精确子串，和 BM25 的模糊检索互补：
          // 找「颜香玫第一次出场在哪」这种具体词，grep 比相关度排序好用。
          final q = s('query');
          if (q.isEmpty) return '错误：需要 query';
          final kb = KnowledgeBase(store, actor: 'agent');
          final out = <String>[];
          for (final d in kb.listDocs(pid)) {
            if (!d.enabled) continue;
            final lines = kb.readText(pid, d.id).split('\n');
            for (var i = 0; i < lines.length && out.length < 40; i++) {
              if (!lines[i].contains(q)) continue;
              final line = lines[i].trim();
              final cut = line.length > 140 ? '${line.substring(0, 140)}…' : line;
              out.add('${d.id}:${i + 1}｜$cut');
            }
            if (out.length >= 40) break;
          }
          if (out.isEmpty) return '知识库里没有包含「$q」的行';
          return '命中 ${out.length} 处（id:行号｜原文）：\n${out.join('\n')}';
        }

        case 'search_knowledge': {
          final q = s('query');
          if (q.isEmpty) return '错误：需要 query';
          final hits = KnowledgeBase(store, actor: 'agent').search(pid, q, limit: 5);
          if (hits.isEmpty) return '知识库里没有匹配「$q」的内容';
          return hits
              .map((h) => '${h.docId}〔${h.heading.isEmpty ? h.title : h.heading}〕'
                  '${h.snippet}')
              .join('\n');
        }

        case 'read_knowledge': {
          final id = s('id');
          final off = int.tryParse(s('offset')) ?? 0;
          // 切片 + 显式报剩余量。原来只在 4000 字处硬切一刀加个「…」，
          // 模型看到的是「资料写到一半断了」，既不知道是截断，也不知道还剩多少。
          String slice(String text) {
            final body = text.length <= off
                ? ''
                : text.substring(off, (off + maxReadChars).clamp(0, text.length));
            final more = text.length - off - body.length;
            if (off == 0 && more <= 0) return text;
            return '（全文 ${text.length} 字，本次第 $off–${off + body.length} 字）\n\n$body'
                '${more > 0 ? '\n…（还有 $more 字，可用 offset=${off + body.length} 继续）' : ''}';
          }

          // 全局条目：`G001` 自有 / `~书名/k001` 引用。读不需要授权。
          if (id.startsWith('G') || id.startsWith('~')) {
            final text = GlobalKnowledge(store, actor: 'agent').readText(id);
            if (text == null) {
              return '错误：全局库里找不到 $id（可能已删除，或来源项目不在了）';
            }
            return slice(text);
          }
          final kb = KnowledgeBase(store, actor: 'agent');
          final doc = kb.listDocs(pid).where((d) => d.id == id).toList();
          if (doc.isEmpty) return '错误：找不到资料 $id';
          return slice(kb.readText(pid, id));
        }

        case 'list_global_knowledge': {
          final docs = GlobalKnowledge(store, actor: 'agent').list();
          if (docs.isEmpty) return '全局知识库是空的。';
          return [
            for (final d in docs)
              '${d['id']}｜${d['title']}｜${d['chars']} 字｜'
                  '${d['origin'] == 'ref' ? '来自《${d['project']}》' : '全局自有'}'
          ].join('\n');
        }

        case 'write_global_knowledge': {
          // **只出票，不落库。**
          //
          // 这是「写入必须授权」的物理保证：这个工具拿不到 commit，
          // 它能做的只有把请求摆到用户面前。Agent 再怎么坚持也没用。
          final op = s('op').isEmpty ? 'create' : s('op');
          final id = s('id');
          final title = s('title');
          final content = s('content');
          if (op != 'create' && id.isEmpty) {
            return '错误：$op 需要指定 id';
          }
          if (op != 'delete' && content.trim().isEmpty && title.isEmpty) {
            return '错误：需要 content 或 title';
          }
          final prep = prepareWrite(
            op: op,
            payload: {
              'id': id,
              'title': title,
              'text': content,
              'project_id': pid,
            },
            fromProject: pid,
          );
          return jsonEncode({
            'pending_ticket': prep['ticket'],
            'preview': prep['preview'],
            'message': '已向用户提交授权请求。**写入尚未发生** —— '
                '要等用户在界面上点确认才落库。'
                '现在可以告诉用户「已提交，请你确认」，然后继续别的事；'
                '不要重试，也不要改用 write_knowledge 绕过去。',
          });
        }

        case 'write_knowledge': {
          final content = s('content');
          if (content.trim().isEmpty) return '错误：正文为空';
          final title = s('title');
          final id = s('id');
          final group = s('group');
          // 只有显式给 true 才勾常驻：模型一冲动把整篇工作记录勾成常驻，
          // 之后每一轮都要为它付 token。
          final always = args['always'] == true;
          final kb = KnowledgeBase(store, actor: 'agent');
          if (id.isNotEmpty) {
            final hit = kb.listDocs(pid).where((d) => d.id == id).toList();
            if (hit.isEmpty) return '错误：找不到资料 $id';
            // 依据不该由模型伪造：只能改自己整理的
            if (hit.first.source != 'ai') {
              return '错误：$id 是用户手写或导入的资料，不能由你改写。'
                  '要新增一份请留空 id。';
            }
            kb.updateDoc(pid, id,
                title: title.isEmpty ? null : title,
                text: content,
                always: always ? true : null);
            if (group.isNotEmpty) kb.assignGroup(pid, [id], group);
            return '已更新资料 $id（${content.length} 字'
                '${group.isEmpty ? '' : '，分组 $group'}'
                '${always ? '，已勾常驻' : ''}）';
          }
          final newId = kb.addDoc(pid,
              title: title.isEmpty ? 'AI 整理' : title,
              text: content,
              group: group,
              always: always,
              source: 'ai');
          return '已新建资料 $newId（${content.length} 字'
              '${group.isEmpty ? '' : '，分组 $group'}'
              '${always ? '，已勾常驻' : ''}）';
        }

        case 'manage_knowledge_groups': {
          final kb = KnowledgeBase(store, actor: 'agent');
          final action = s('action').toLowerCase();
          final docs = kb.listDocs(pid);

          if (action.isEmpty || action == 'list') {
            final counts = <String, int>{};
            for (final d in docs) {
              if (d.group.isNotEmpty) counts[d.group] = (counts[d.group] ?? 0) + 1;
            }
            final names = [...kb.groupList(pid)];
            for (final g in counts.keys) {
              if (!names.contains(g)) names.add(g);
            }
            if (names.isEmpty) return '还没有分组。知识库 ${docs.length} 篇，全部未分组。';
            final buf = StringBuffer('知识库分组（${names.length} 组 / ${docs.length} 篇）：\n');
            for (final g in names) {
              final ids = [
                for (final d in docs)
                  if (d.group == g) d.id
              ];
              buf.writeln('- $g｜${ids.length} 篇'
                  '${ids.isEmpty ? '（空组）' : '：${ids.join(' ')}'}');
            }
            final loose = docs.where((d) => d.group.isEmpty).length;
            if (loose > 0) buf.writeln('未分组：$loose 篇');
            return buf.toString().trim();
          }

          if (action == 'create') {
            final name = s('name');
            if (name.isEmpty) return '错误：name 为空';
            final existed = kb.groupList(pid).contains(name);
            final names = kb.createGroup(pid, name);
            return existed
                ? '分组「$name」已经存在。'
                : '已建分组「$name」，现在共 ${names.length} 个组。';
          }

          if (action == 'assign') {
            final ids = [for (final i in (args['ids'] as List?) ?? const []) '$i'];
            if (ids.isEmpty) return '错误：ids 为空';
            final target = s('group');
            final moved = kb.assignGroup(pid, ids, target);
            return moved == 0
                ? '没有资料被移动（id 可能不存在，或者本来就在这个组）。'
                : '已把 $moved 篇资料移到「${target.isEmpty ? '未分组' : target}」。';
          }

          if (action == 'rename') {
            final name = s('name');
            final newName = s('new_name');
            if (name.isEmpty || newName.isEmpty) {
              return '错误：name 与 new_name 都不能为空';
            }
            final moved = kb.renameGroup(pid, name, newName);
            return moved == 0
                ? '分组「$name」不存在或里面没有资料，没有改动。'
                : '分组「$name」已改名「$newName」，$moved 篇跟着走。';
          }

          if (action == 'delete') {
            final name = s('name');
            if (name.isEmpty) return '错误：name 为空';
            final moved = kb.dissolveGroup(pid, name);
            return '已解散分组「$name」，$moved 篇资料退回未分组（资料一篇都没删）。';
          }

          return '错误：不认识的 action「$action」，可用 list / create / assign / rename / delete';
        }

        case 'recall': {
          final q = s('query');
          if (q.isEmpty) return '错误：需要 query';
          final hits = decisions.matching(pid, chapterId: q, text: q, limit: 5);
          if (hits.isEmpty) return '没找到相关记录。换个说法再查，或者直接 read_chapter 看原文。';
          return hits.map((d) {
            final at = DateTime.fromMillisecondsSinceEpoch(d.at);
            final hh = at.hour.toString().padLeft(2, '0');
            final mm = at.minute.toString().padLeft(2, '0');
            return '${d.id}（${at.month}/${at.day} $hh:$mm）${d.line}';
          }).join('\n');
        }

        case 'brain_tree':
          return BrainStore(store).tree(pid);

        case 'brain_find': {
          final q = s('query');
          if (q.isEmpty) return '错误：需要 query';
          final scope = s('scope');
          final limit = int.tryParse(s('limit')) ?? 6;
          final hits = BrainStore(store).find(pid, q,
              scope: scope, limit: limit.clamp(1, 12).toInt());
          if (hits.isEmpty) return '外置大脑里没有匹配「$q」的条目（可以 brain_tree 看有什么）。';
          return [
            '检索轨迹：${hits.first.trace.join(' → ')}',
            for (final h in hits)
              '${h.node.uri}〔${h.score.toStringAsFixed(2)}〕${h.node.l0}',
            '要看细节：brain_read(uri, level="L1")',
          ].join('\n');
        }

        case 'brain_read': {
          final uri = s('uri');
          if (uri.isEmpty) return '错误：需要 uri';
          return BrainStore(store).read(pid, uri, level: s('level').toUpperCase());
        }

        case 'brain_commit': {
          final kind = s('kind');
          final title = s('title');
          final content = s('content');
          if (title.isEmpty || content.isEmpty) return '错误：需要 title 和 content';
          return BrainStore(store).commit(pid,
              kind: kind, title: title, content: content);
        }

        case 'add_debt':
          final nm = s('name');
          if (nm.isEmpty) return '错误：name 为空';
          final id = _nextId(book.debts.map((d) => d.id), 'd', width: 3);
          book.debts.add(Debt(id: id, name: nm, planted: s('planted'), due: s('due')));
          store.save(book);
          return '已记下伏笔 [$id] $nm，计划 ${s('due').isEmpty ? '未定' : s('due')} 回收';

        case 'resolve_debt':
          final d = _debt(book, s('name'));
          if (d == null) return '错误：找不到伏笔 ${s('name')}';
          d.resolved = s('chapter_id').isEmpty ? 'done' : s('chapter_id');
          store.save(book);
          return '已回收伏笔 [${d.id}] ${d.name}';

        case 'rename_chapter': {
          final cid = s('chapter_id').trim();
          final title = s('title').trim();
          if (cid.isEmpty || title.isEmpty) return '错误：需要 chapter_id 和 title';
          final book = store.get(pid);
          final ch = book?.chapter(cid);
          if (book == null || ch == null) return '错误：找不到章节 $cid';
          final old = ch.title;
          if (old == title) return '标题本来就是「$title」';
          ch.title = title;
          store.save(book);
          return '已把 $cid 的标题从「$old」改成「$title」';
        }

        case 'renumber_chapters': {
          final book = store.get(pid);
          if (book == null) return '错误：书不存在';
          final dry = s('dry_run').trim().toLowerCase() == 'true';
          final sorted = [...book.chapters]
            ..sort((a, b) => a.order.compareTo(b.order));
          // 保留「第N章」后面的副标题，只换序号
          final re = RegExp(r'^第\s*[0-9零一二三四五六七八九十百千两]+\s*[章回节]\s*(.*)$');
          final changes = <String>[];
          for (var i = 0; i < sorted.length; i++) {
            final ch = sorted[i];
            final m = re.firstMatch(ch.title.trim());
            // 顺手抹掉导入时为了去重加的「(2)」「（3）」——
            // 编号理顺之后它就是噪音（第31章 (2) 读着像还有第二个第31章）。
            final tail = (m?.group(1) ?? '')
                .replaceAll(RegExp(r'\s*[（(]\d+[)）]\s*$'), '')
                .trim();
            final want = tail.isEmpty ? '第${i + 1}章' : '第${i + 1}章 $tail';
            if (ch.title.trim() != want) {
              changes.add('${ch.title} → $want');
              if (!dry) ch.title = want;
            }
          }
          if (changes.isEmpty) return '章节标题已经是顺序的，不用改';
          if (!dry) store.save(book);
          final body = changes.take(80).join('\n');
          final more = changes.length > 80 ? '\n…共 ${changes.length} 处' : '';
          return (dry ? '预览（还没落盘，共 ${changes.length} 处）：\n' : '已改 ${changes.length} 处：\n')
              + body + more;
        }

        case 'set_chapter_plan':
          final ch = book.chapter(s('chapter_id'));
          if (ch == null) return '错误：找不到章节 ${s('chapter_id')}';
          if (s('pov').isNotEmpty) {
            final c = _character(book, s('pov'));
            if (c != null) ch.pov = c.id;
          }
          final present = (args['present'] as List?) ?? const [];
          if (present.isNotEmpty) {
            final ids = <String>[];
            for (final n in present) {
              final c = _character(book, '$n');
              if (c != null) ids.add(c.id);
            }
            ch.scenes = [Scene(id: 's1', present: ids)];
          }
          final debts = (args['debts'] as List?) ?? const [];
          if (debts.isNotEmpty) ch.debts = [for (final d in debts) '$d'];
          store.save(book);
          return '已更新 ${ch.id} 的章节计划';

        case 'scaffold_book':
          return scaffoldBook(store, pid, args);

        case 'create_chapter':
          final title = s('title');
          final ch = store.addChapter(pid, title);
          return '已新建章节 ${ch.id} ${ch.display}';

        // ---- 有声小说 ----
        case 'tts_status':
          return _ttsStatus(book);

        case 'generate_illustration':
          return _illustrate(book, s('prompt'), s('chapter_id'), s('size'), s('model'));

        case 'illustration_ops':
          return runIllustrationOps(store, book, args);

        case 'text_ops':
          return runTextOps(store, book, args);

        case 'tts_cast':
          return _ttsCast(book, s('action'), s('character'), s('voice'),
              args['speed'] is num ? (args['speed'] as num).toDouble() : 1.0);

        case 'tts_synthesize':
          return _ttsSynth(
            book,
            s('chapter_id'),
            args['force'] == true,
            s('scope'),
            int.tryParse('${args['from'] ?? ''}') ?? 0,
            int.tryParse('${args['to'] ?? ''}') ?? 0,
          );

        case 'tts_setup':
          return _ttsSetup(args);

        case 'tts_export':
          return _ttsExport(book, s('scope'), s('chapter_id'), s('format'));

        default:
          return '错误：未知工具 $name';
      }
    } catch (e) {
      // 工具错误要回喂给模型，不能中断循环
      return '工具执行失败：$e';
    }
  }

  /// 正文变了之后，要不要作废旧摘要。
  ///
  /// 以前是**每次写入都清空摘要** —— 而摘要要靠 `refresh_summary` 再花一次
  /// LLM 调用重算。实测那一轮写了 21 次，等于 21 次作废。
  /// 但多数写入只是补/改一小段，旧摘要依然成立。改成
  /// 「字数变化超过原文 25% 才作废」，让摘要跟着实质变化走。
  static void _invalidateSummaryIfBigChange(
    StoreApi store,
    String pid,
    String cid,
    String before,
    String after,
  ) {
    final a = before.trim().length;
    if (a == 0) return; // 原本是空章，没有可作废的摘要
    final b = after.trim().length;
    if ((a - b).abs() <= a * 0.25) return;
    store.setSummary(pid, cid, '');
  }

  static String _nextId(Iterable<String> existing, String prefix, {int width = 0}) {
    final used = existing.toSet();
    var n = 1;
    while (true) {
      final num = width > 0 ? '$n'.padLeft(width, '0') : '$n';
      final cand = '$prefix$num';
      if (!used.contains(cand)) return cand;
      n++;
    }
  }

  /// 给模型看的工具清单（OpenAI tools 格式）。
  List<Map<String, Object?>> get schemaList => [for (final t in specs) t.toJson()];

  static Map<String, Object?> parseArgs(String raw) {
    try {
      final v = jsonDecode(raw.isEmpty ? '{}' : raw);
      if (v is Map) return v.map((k, x) => MapEntry('$k', x));
    } catch (_) {
      // 模型把参数写坏了：当成空参数，让它看到"工具执行失败"再自己改
    }
    return const {};
  }
}
