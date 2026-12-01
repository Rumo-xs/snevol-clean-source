/// 引擎侧的只读视图模型。字段与 contracts/ 的 schema 对应。
class ModelInfo {
  ModelInfo({
    required this.id,
    required this.label,
    required this.ctxIn,
    required this.ctxOut,
    required this.caps,
    required this.priceIn,
    required this.priceOut,
    required this.quality,
    this.apiId = '',
  });

  final String id;

  /// 发给上游的名字。网关常要求 provider/model 形式，留空则等于 id。
  final String apiId;
  final String label;
  final int ctxIn;
  final int ctxOut;
  final List<String> caps;
  final double priceIn;
  final double priceOut;
  final Map<String, int> quality;

  /// 这一条模型是干什么的：`text` / `image` / `video` / `audio` / `embedding` / `3d`。
  ///
  /// 由 caps 推导而不是读声明里的 `kind` —— caps 是引擎真的会用来筛模型的字段，
  /// `kind` 只是给人看的标签。两处口径不一致时，以引擎能用的那个为准
  /// （否则会出现「界面归到图片类、引擎却当它是对话模型」的分裂）。
  ///
  /// 顺序有讲究：embedding 模型也带 `vision`，必须先于 text 判掉，
  /// 否则向量模型会被归进"文本"里，用户会拿它当聊天模型点。
  String get kind {
    if (caps.contains('image')) return 'image';
    if (caps.contains('video')) return 'video';
    if (caps.contains('three_d')) return '3d';
    if (caps.contains('embedding')) return 'embedding';
    if (caps.contains('tts') || caps.contains('asr')) return 'audio';
    return 'text';
  }

  String get kindLabel => switch (kind) {
        'image' => '图片',
        'video' => '视频',
        'audio' => '语音',
        'embedding' => '向量',
        '3d' => '3D',
        _ => '文本',
      };

  factory ModelInfo.fromJson(Map<String, dynamic> j) {
    final price = (j['price'] as Map?)?.cast<String, dynamic>() ?? {};
    final q = (j['quality'] as Map?)?.cast<String, dynamic>() ?? {};
    return ModelInfo(
      id: j['id'] as String,
      apiId: j['api_id'] as String? ?? '',
      label: (j['label'] as String?)?.isNotEmpty == true ? j['label'] as String : j['id'] as String,
      ctxIn: (j['ctx_in'] as num?)?.toInt() ?? 0,
      ctxOut: (j['ctx_out'] as num?)?.toInt() ?? 0,
      caps: ((j['caps'] as List?) ?? []).map((e) => e.toString()).toList(),
      priceIn: (price['input'] as num?)?.toDouble() ?? 0,
      priceOut: (price['output'] as num?)?.toDouble() ?? 0,
      quality: q.map((k, v) => MapEntry(k, (v as num).toInt())),
    );
  }

  String get priceLabel {
    if (priceIn == 0 && priceOut == 0) return '免费 / 本地';
    return '\$${priceIn.toStringAsFixed(2)} / \$${priceOut.toStringAsFixed(2)}';
  }

  String get ctxLabel {
    // 图片/视频/3D 模型没有 token 上下文，显示 0k 会让人以为是配置错了
    if (ctxIn <= 0) return '—';
    if (ctxIn >= 1000000) return '${(ctxIn / 1000000).toStringAsFixed(1)}M';
    return '${(ctxIn / 1000).round()}k';
  }
}

class ProviderInfo {
  ProviderInfo({
    required this.id,
    required this.label,
    required this.protocol,
    required this.baseUrl,
    required this.hasKey,
    required this.keyMasked,
    required this.models,
    this.enabled = true,
    this.source = 'builtin',
    this.authType = 'bearer',
    this.keyRef = '',
    this.notes = '',
    this.quirks = const {},
  });

  final String id;
  final String label;
  final String protocol;
  final String baseUrl;
  final bool hasKey;
  final String keyMasked;
  final List<ModelInfo> models;
  final bool enabled;
  final String source; // builtin | custom | overridden
  final String authType;
  final String keyRef;
  final String notes;

  /// 厂商声明的 `quirks` 原文。编辑器**必须原样带回去** ——
  /// 这里丢一次（比如 `no_temperature`），保存后就会真的按默认发 temperature，
  /// opencode 那类只认默认值的上游立刻 400。
  final Map<String, dynamic> quirks;

  bool get isCustom => source == 'custom' || source == 'overridden';

  factory ProviderInfo.fromJson(Map<String, dynamic> j) {
    final auth = (j['auth'] as Map?)?.cast<String, dynamic>() ?? {};
    return ProviderInfo(
      id: j['id'] as String,
      label: (j['label'] as String?)?.isNotEmpty == true ? j['label'] as String : j['id'] as String,
      protocol: j['protocol'] as String? ?? 'openai',
      baseUrl: j['base_url'] as String? ?? '',
      hasKey: j['has_key'] as bool? ?? false,
      keyMasked: j['key_masked'] as String? ?? '',
      enabled: j['enabled'] as bool? ?? true,
      source: j['source'] as String? ?? 'builtin',
      authType: auth['type'] as String? ?? 'bearer',
      keyRef: auth['key_ref'] as String? ?? '',
      notes: j['notes'] as String? ?? '',
      quirks: ((j['quirks'] as Map?) ?? const {}).cast<String, dynamic>(),
      models: ((j['models'] as List?) ?? [])
          .map((e) => ModelInfo.fromJson((e as Map).cast<String, dynamic>()))
          .toList(),
    );
  }
}

class LlmEvent {  LlmEvent({
    required this.type,
    this.text = '',
    this.message = '',
    this.usage,
    this.blocks = const [],
    this.totalChars = 0,
    this.task = '',
    this.data = const {},
  });

  final String type; // delta | reasoning | usage | done | error | context
  final String text;
  final String message;
  final LlmUsage? usage;
  final List<Map<String, dynamic>> blocks;
  final int totalChars;
  final String task;

  /// 事件的附加载荷（`permission_required` 用它带 ticket 与预览）。
  final Map<String, dynamic> data;

  factory LlmEvent.fromJson(Map<String, dynamic> j) {
    return LlmEvent(
      type: j['type'] as String? ?? 'delta',
      // 兼容两种键名：Python 引擎用 `text`，早期的 Dart 路由用的是 `content`。
      // 只认一个的话，传输层换了实现就会"帧全到、正文空"。
      text: (j['text'] ?? j['content']) as String? ?? '',
      message: j['message'] as String? ?? '',
      task: j['task'] as String? ?? '',
      totalChars: (j['total_chars'] as num?)?.toInt() ?? 0,
      blocks: ((j['blocks'] as List?) ?? [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList(),
      usage: j['usage'] == null
          ? null
          : LlmUsage.fromJson((j['usage'] as Map).cast<String, dynamic>()),
      data: ((j['args'] as Map?) ?? const {}).cast<String, dynamic>(),
    );
  }
}

class LlmUsage {
  LlmUsage({
    required this.input,
    required this.output,
    required this.cost,
    this.cachedTokens = 0,
  });

  final int input;
  final int output;
  final double cost;
  final int cachedTokens;

  factory LlmUsage.fromJson(Map<String, dynamic> j) {
    return LlmUsage(
      input: (j['input_tokens'] as num?)?.toInt() ?? 0,
      output: (j['output_tokens'] as num?)?.toInt() ?? 0,
      cost: (j['cost_usd'] as num?)?.toDouble() ?? 0,
      cachedTokens: (j['cached_tokens'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 工作区里的一个文本文件。
class WorkspaceEntry {
  WorkspaceEntry({required this.path, required this.name, required this.size});

  final String path;
  final String name;
  final int size;

  factory WorkspaceEntry.fromJson(Map<String, dynamic> j) => WorkspaceEntry(
        path: j['path'] as String,
        name: j['name'] as String,
        size: (j['size'] as num?)?.toInt() ?? 0,
      );
}

// ---- 小说项目 ----

class ChapterInfo {
  ChapterInfo({
    required this.id,
    required this.title,
    required this.order,
    this.summary = '',
    this.words = 0,
    this.pov = '',
    this.present = const [],
    this.debts = const [],
  });

  final String id;
  final String title;
  final int order;
  final String summary;
  final int words;
  final String pov;
  final List<String> present;   // 在场角色 id
  final List<String> debts;     // 本章要回收的伏笔 id

  String get display => title.isNotEmpty ? title : id;

  factory ChapterInfo.fromJson(Map<String, dynamic> j) {
    final scenes = (j['scenes'] as List?) ?? [];
    final present = <String>{};
    for (final s in scenes) {
      for (final id in ((s as Map)['present'] as List?) ?? []) {
        present.add(id.toString());
      }
    }
    return ChapterInfo(
      id: j['id'] as String,
      title: j['title'] as String? ?? '',
      order: (j['order'] as num?)?.toInt() ?? 0,
      summary: j['summary'] as String? ?? '',
      words: (j['words'] as num?)?.toInt() ?? 0,
      pov: j['pov'] as String? ?? '',
      present: present.toList(),
      debts: (((j['debts'] as List?) ?? []).map((e) => e.toString())).toList(),
    );
  }
}

class VolumeInfo {
  VolumeInfo({required this.index, this.title = '', this.summary = ''});

  final int index;
  final String title;
  final String summary;

  String get display => title.isNotEmpty ? title : '第$index卷';

  factory VolumeInfo.fromJson(Map<String, dynamic> j) => VolumeInfo(
        index: (j['index'] as num?)?.toInt() ?? 1,
        title: j['title'] as String? ?? '',
        summary: j['summary'] as String? ?? '',
      );
}

class DebtInfo {
  DebtInfo({required this.id, required this.name, this.planted = '', this.due = '', this.resolved = ''});

  final String id;
  final String name;
  final String planted;
  final String due;
  final String resolved;

  bool get open => resolved.isEmpty;

  factory DebtInfo.fromJson(Map<String, dynamic> j) => DebtInfo(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        planted: j['planted'] as String? ?? '',
        due: j['due'] as String? ?? '',
        resolved: j['resolved'] as String? ?? '',
      );
}

class CharacterInfo {
  CharacterInfo({
    required this.name,
    this.id = '',
    this.role = '',
    this.desc = '',
    this.aliases = const [],
    this.gender = '',
    this.age = '',
    this.identity = '',
    this.personality = '',
    this.appearance = '',
    this.skills = '',
    this.speech = '',
    this.background = '',
    this.status = '',
    this.firstChapter = '',
  });

  final String id;
  final String name;
  final String role;
  final String desc;
  final List<String> aliases;
  final String gender;
  final String age;
  final String identity;
  final String personality;
  final String appearance;
  final String skills;
  final String speech;
  final String background;
  final String status;
  final String firstChapter;

  String get tag {
    final bits = [role, if (age.isNotEmpty) '$age岁', if (gender.isNotEmpty) gender];
    return bits.where((e) => e.isNotEmpty).join(' · ');
  }

  factory CharacterInfo.fromJson(Map<String, dynamic> j) => CharacterInfo(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        role: j['role'] as String? ?? '',
        desc: j['desc'] as String? ?? '',
        aliases: ((j['aliases'] as List?) ?? []).map((e) => e.toString()).toList(),
        gender: j['gender'] as String? ?? '',
        age: j['age'] as String? ?? '',
        identity: j['identity'] as String? ?? '',
        personality: j['personality'] as String? ?? '',
        appearance: j['appearance'] as String? ?? '',
        skills: j['skills'] as String? ?? '',
        speech: j['speech'] as String? ?? '',
        background: j['background'] as String? ?? '',
        status: j['status'] as String? ?? '',
        firstChapter: j['first_chapter'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'role': role,
        'desc': desc,
        'aliases': aliases,
        'gender': gender,
        'age': age,
        'identity': identity,
        'personality': personality,
        'appearance': appearance,
        'skills': skills,
        'speech': speech,
        'background': background,
        'status': status,
      };
}

class ProjectInfo {
  ProjectInfo({
    required this.id,
    required this.title,
    this.premise = '',
    this.logline = '',
    this.genre = '',
    this.cover = '',
    this.chapters = const [],
    this.characters = const [],
    this.debts = const [],
    this.volumes = const [],
  });

  final String id;
  final String title;
  final String premise;
  final String logline;
  final String genre;

  /// 封面图的绝对路径（引擎扫 `<书>/cover.*` 得到）。空串 = 没有封面。
  final String cover;
  final List<ChapterInfo> chapters;
  final List<CharacterInfo> characters;
  final List<DebtInfo> debts;
  final List<VolumeInfo> volumes;

  int get totalWords => chapters.fold(0, (a, c) => a + c.words);

  factory ProjectInfo.fromJson(Map<String, dynamic> j) => ProjectInfo(
        id: j['id'] as String,
        title: j['title'] as String? ?? '',
        premise: j['premise'] as String? ?? '',
        logline: j['logline'] as String? ?? '',
        genre: j['genre'] as String? ?? '',
        cover: j['cover'] as String? ?? '',
        chapters: ((j['chapters'] as List?) ?? [])
            .map((e) => ChapterInfo.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
        characters: ((j['characters'] as List?) ?? [])
            .map((e) => CharacterInfo.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
        debts: ((j['debts'] as List?) ?? [])
            .map((e) => DebtInfo.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
        volumes: ((j['volumes'] as List?) ?? [])
            .map((e) => VolumeInfo.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
      );
}

/// 一次请求日志。
class RunLog {
  RunLog({
    required this.id,
    required this.task,
    required this.model,
    required this.inputTokens,
    required this.outputTokens,
    required this.cachedTokens,
    required this.cost,
    required this.ok,
    required this.error,
    required this.durationMs,
    this.finish = '',
    this.streamEnd = '',
    this.cut = '',
  });

  final int id;
  final String task;
  final String model;
  final int inputTokens;
  final int outputTokens;
  final int cachedTokens;
  final double cost;
  final bool ok;
  final String error;
  final int durationMs;

  /// 上游的结束原因。**空串本身是证据**：一次都没收到，说明流是被关掉的。
  final String finish;

  /// `done` / `eof` / `buffer` / `error`。
  final String streamEnd;

  /// 截断原因（max_tokens / content_filter / eof_no_done / soft_cut）。
  /// 非空 = 这一轮没说完。见 docs/RUNTIME_DIAG.md。
  final String cut;

  factory RunLog.fromJson(Map<String, dynamic> j) => RunLog(
        id: (j['id'] as num?)?.toInt() ?? 0,
        task: j['task'] as String? ?? '',
        model: j['model'] as String? ?? '',
        inputTokens: (j['input_tokens'] as num?)?.toInt() ?? 0,
        outputTokens: (j['output_tokens'] as num?)?.toInt() ?? 0,
        cachedTokens: (j['cached_tokens'] as num?)?.toInt() ?? 0,
        cost: (j['cost_usd'] as num?)?.toDouble() ??
            (j['cost'] as num?)?.toDouble() ??
            0,
        // 引擎给的是 **bool**，这里以前只认数字 0/1：`true as num?` 直接抛
        // CastError → 整条记录解析失败 → `loadRuns()` 的 catch 把异常吞掉 →
        // 「请求日志」永远显示「暂无」，而 usage.jsonl 里明明有几千行。
        ok: j['ok'] == true ||
            (j['ok'] is num && (j['ok'] as num).toInt() == 1),
        error: j['error'] as String? ?? '',
        durationMs: (j['duration_ms'] as num?)?.toInt() ?? 0,
        finish: j['finish'] as String? ?? '',
        streamEnd: j['end'] as String? ?? '',
        cut: j['cut'] as String? ?? '',
      );
}


/// Agent 执行过程中的一个事件。
class AgentEvent {
  AgentEvent({
    required this.type,
    this.step = 0,
    this.name = '',
    this.args = const {},
    this.preview = '',
    this.chars = 0,
    this.content = '',
    this.message = '',
    this.usage,
    this.elapsedMs = 0,
    this.task = '',
    this.steps = 0,
    this.agent = '',
    this.parts = const [],
    this.used = 0,
    this.actual = 0,
    this.limit = 0,
    this.hint = '',
    this.stopped = '',
    this.stop = '',
    this.call = '',
    this.mood = '',
    this.affinity = 0,
    this.lastLine = '',
    this.agents = const [],
    this.count = 0,
  });

  final String type; // thinking | tool_call | tool_result | final | error
  final int step;
  final String name;
  final Map<String, dynamic> args;
  final String preview;
  final int chars;
  final String content;
  final String message;
  final LlmUsage? usage;
  final int elapsedMs;
  final String task;     // delegate 的任务描述
  final int steps;       // 子代理用了多少步
  final String agent;    // 子代理 id
  final List<Map<String, dynamic>> parts; // 上下文构成
  final int used;        // 估算占用 token
  final int actual;      // 供应商真实回的 prompt_tokens（0=还没有）
  final int limit;       // 模型窗口
  final String hint;     // 路由判定说明
  final String stopped;  // 因预算/无进展/步数停下时的原因
  /// 子代理这一次调用的停止原因（delegate_done 专有）。
  /// 之前引擎发的是 `stop`，这里只读 `stopped`/`reason`，键名对不上，
  /// 于是子代理每一次失败在界面上都显示成一次正常返回。
  final String stop;
  /// 子代理调用的身份（`researcher@3s0` 这种）：同一个 agent 被委派多次时，
  /// 靠它把每次的输出分开，不然第二次会连第一次的内容一起显示。
  final String call;
  final List<String> agents;

  /// character 事件带的：她此刻的情绪、亲密度、刚说过的最后一句。
  /// 由引擎决定，客户端只照着画 —— 不再从界面状态反推。
  final String mood;
  final int affinity;
  final String lastLine;
  final int count;

  factory AgentEvent.fromJson(Map<String, dynamic> j) => AgentEvent(
        type: j['type'] as String? ?? '',
        step: (j['step'] as num?)?.toInt() ?? 0,
        name: j['name'] as String? ?? '',
        args: ((j['args'] as Map?) ?? const {}).cast<String, dynamic>(),
        preview: j['preview'] as String? ?? '',
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        content: j['content'] as String? ?? '',
        message: j['message'] as String? ?? '',
        elapsedMs: (j['elapsed_ms'] as num?)?.toInt() ?? 0,
        task: j['task'] as String? ?? '',
        steps: (j['steps'] as num?)?.toInt() ?? 0,
        agent: j['agent'] as String? ?? '',
        parts: ((j['parts'] as List?) ?? const [])
            .map((e) => (e as Map).cast<String, dynamic>())
            .toList(),
        used: (j['used'] as num?)?.toInt() ?? 0,
        actual: (j['actual'] as num?)?.toInt() ?? 0,
        limit: (j['limit'] as num?)?.toInt() ?? 0,
        hint: j['hint'] as String? ?? '',
        mood: j['mood'] as String? ?? '',
        affinity: (j['affinity'] as num?)?.toInt() ?? 0,
        lastLine: j['last_line'] as String? ?? '',
        // 引擎的 stopped 事件带的是 reason（「超过 40 步」这种），
        // 前端一直只读 stopped，于是「为什么停下」永远是空。
        stopped: (j['stopped'] ?? j['reason']) as String? ?? '',
        stop: j['stop'] as String? ?? '',
        call: j['call'] as String? ?? '',
        agents: ((j['agents'] as List?) ?? []).map((e) => e.toString()).toList(),
        count: (j['count'] as num?)?.toInt() ?? 0,
        // 兼容两种载荷：规范形态是 `{'usage': {...}}`（与 final 一致）；
        // 老引擎会把 token 数平铺在顶层，那种也要认，否则升级不同步就丢数。
        usage: j['usage'] != null
            ? LlmUsage.fromJson((j['usage'] as Map).cast<String, dynamic>())
            : (j['input_tokens'] != null
                ? LlmUsage.fromJson(j.cast<String, dynamic>())
                : null),
      );
}

/// 模型级偏好：上下文档位 + 推理强度。
///
/// 它决定的是「这一次请求给多大空间、用多大力气」，不是厂商怎么接。
/// 所以它存在引擎的 preferences.json，而不是 providers/*.json。
class ModelPref {
  const ModelPref({this.ctx = '300k', this.effort = ''});

  final String ctx; // 300k | 1m
  final String effort; // '' | low | medium | high

  factory ModelPref.fromJson(Map<String, dynamic> j) => ModelPref(
        ctx: j['ctx'] as String? ?? '300k',
        effort: j['effort'] as String? ?? '',
      );

  ModelPref copyWith({String? ctx, String? effort}) =>
      ModelPref(ctx: ctx ?? this.ctx, effort: effort ?? this.effort);

  /// 单次运行的 token 上限。窗口的一半留给输出与工具往返。
  /// 单轮 token 上限。0 = 不限制 —— 长任务（整本通读、多章连写）不该被掐断。
  /// 档位现在只影响"上下文窗口"（圆饼分母），不再兼管预算。
  int get budget => 0;

  String get ctxLabel => ctx == '1m' ? '1M' : '300K';

  String get effortLabel => switch (effort) {
        'low' => '低',
        'medium' => '中',
        'high' => '高',
        _ => '默认',
      };
}

/// 一次子代理委派的快照。
///
/// 时间线里那两行「委派给 X / X 返回」只是索引。真要判断这个子代理
/// 干没干活，得看四样东西：给它的任务、它想了什么、它交回来的原文、
/// 以及它是自己收尾还是被打断的。
class SubAgentRun {
  const SubAgentRun({
    required this.call,
    required this.agent,
    required this.name,
    this.task = '',
    this.step = 0,
    this.thinking = '',
    this.stream = '',
    this.result = '',
    this.stop = '',
    this.chars = 0,
    this.subSteps = 0,
    this.elapsedMs = 0,
    this.done = false,
  });

  final String call;      // researcher@3s0 —— 一次调用的身份
  final String agent;     // researcher
  final String name;      // 资料员
  final String task;      // 主代理给它的自包含任务
  final int step;         // 主代理的第几步派的
  final String thinking;  // 思维链
  final String stream;    // 实时输出（delegate_done 之前）
  final String result;    // 最终返回原文
  final String stop;      // 停止原因（空 = 自己收尾的）
  final int chars;
  final int subSteps;
  final int elapsedMs;
  final bool done;

  /// 有结论用结论；还在跑就先用实时流顶着
  String get body => result.isNotEmpty ? result : stream;

  /// 它其实没干活 —— 不是「查完了」，是「没查成」。
  bool get failed {
    if (stop.isEmpty) return false;
    const words = ['失败', '异常', '没有产出', '报错', '中断'];
    return words.any((w) => stop.contains(w));
  }

  /// 跑完了，但交回来不到一屏 —— 「未找到」也算，但至少要让人看见。
  bool get emptyHanded => done && !failed && body.trim().length < 40;
}

/// 会话里的一步。只存展示信息，不存工具协议结构。
class ChatStep {
  const ChatStep({
    this.type = '',
    this.name = '',
    this.label = '',
    this.detail = '',
    this.chars = 0,
    this.ok = true,
    this.body = '',
  });

  final String type;
  final String name;
  final String label;
  final String detail;
  final int chars;
  final bool ok;

  /// 这一步的完整正文（目前只有 delegate_done 用：子代理说了什么）。
  /// detail 是摘要，body 是原文 —— 摘要折叠时看，原文展开时看。
  final String body;

  factory ChatStep.fromJson(Map<String, dynamic> j) => ChatStep(
        type: j['type'] as String? ?? '',
        name: j['name'] as String? ?? '',
        label: j['label'] as String? ?? '',
        detail: j['detail'] as String? ?? '',
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        ok: j['ok'] as bool? ?? true,
        body: j['body'] as String? ?? '',
      );
}

/// 一轮对话：用户说了什么、跑了哪些步、最后答了什么。
class ChatTurn {
  const ChatTurn({
    this.id = '',
    this.ts = 0,
    this.instruction = '',
    this.answer = '',
    this.error = '',
    this.stop = '',
    this.model = '',
    this.steps = const [],
    this.stepCount = 0,
    this.elapsedMs = 0,
    this.inTokens = 0,
    this.outTokens = 0,
    this.cachedTokens = 0,
    this.runId = 0,
    this.creditsUsed,
  });

  final String id;
  final double ts;
  final String instruction;
  final String answer;
  final String error;
  final String stop; // 预算/无进展/步数保险丝停下时的原因
  final String model;
  final List<ChatStep> steps;
  /// 这一轮真实跑了多少步（引擎计数）；0 = 旧数据，退回按步骤条数估
  final int stepCount;

  /// 这一轮的实际开销，鼠标悬停时才显示。0 = 旧数据，不显示
  final int elapsedMs;
  final int inTokens;
  final int outTokens;
  final int cachedTokens;

  /// 这一轮在用量表里的 run id（0 = 老数据），积分结算是后台异步的
  final int runId;

  /// 这一轮消耗的积分；null = 不计积分，或还没结算完
  final double? creditsUsed;

  /// 有没有可显示的开销数据
  /// 只有缓存命中、没有入出 token 的情况虽然罕见，但不该因此整行不显示。
  bool get hasCost =>
      elapsedMs > 0 || inTokens > 0 || outTokens > 0 || cachedTokens > 0;

  bool get done => answer.isNotEmpty || error.isNotEmpty;

  factory ChatTurn.fromJson(Map<String, dynamic> j) => ChatTurn(
        id: j['id'] as String? ?? '',
        ts: (j['ts'] as num?)?.toDouble() ?? 0,
        instruction: j['instruction'] as String? ?? '',
        answer: j['answer'] as String? ?? '',
        error: j['error'] as String? ?? '',
        stop: j['stop'] as String? ?? '',
        model: j['model'] as String? ?? '',
        steps: ((j['steps'] as List?) ?? [])
            .map((e) => ChatStep.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
        stepCount: (j['step_count'] as num?)?.toInt() ?? 0,
        elapsedMs: (j['elapsed_ms'] as num?)?.toInt() ?? 0,
        runId: (j['run_id'] as num?)?.toInt() ?? 0,
        creditsUsed: (j['credits_used'] as num?)?.toDouble(),
        inTokens: (j['input_tokens'] as num?)?.toInt() ?? 0,
        outTokens: (j['output_tokens'] as num?)?.toInt() ?? 0,
        cachedTokens: (j['cached_tokens'] as num?)?.toInt() ?? 0,
      );
}
