import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';

import 'audio_state.dart';
import 'agent_debug.dart';
import 'engine_client.dart';
import 'models.dart';

enum EngineStatus { connecting, ready, offline }

/// 全局应用状态。P0 只用一个 ChangeNotifier，不引额外状态库。
class AppState extends ChangeNotifier {
  AppState({required this.client});

  /// 引擎地址不是一辈子固定的：拉起失败重试、引擎中途死掉重启，都要能换。
  EngineClient client;

  EngineStatus status = EngineStatus.connecting;
  String statusDetail = '正在连接引擎…';
  /// 当前运行的 Dart 包构建时间（从 kernel_blob 的修改时间读）。
  /// 排查「我打开的是不是新包」用，比口头确认靠谱。
  String buildStamp = '';

  List<ProviderInfo> providers = const [];
  Map<String, dynamic> usage = const {};

  /// 用量累计（近 30 天，所有模型）。底部那条状态栏用它，换模型不清零。
  Map<String, dynamic> usageTotal = const {};
  List<Map<String, dynamic>> usageByModel = const [];

  /// 模型级偏好（上下文档位 / 推理强度），存在引擎侧，重启后还在。
  Map<String, ModelPref> modelPrefs = const {};

  List<WorkspaceEntry> entries = const [];
  String? openPath;
  bool dirty = false;

  // ---- 项目（一书一目录，切换时整体换掉，绝不混用）----
  List<ProjectInfo> projects = const [];
  ProjectInfo? currentProject;

  /// 标签栏里打开着的项目 id（按打开顺序）。
  ///
  /// **切走不等于关掉**：多开的目的是在几本书之间来回翻，
  /// 所以切到别的书时，这本仍然留在栏里，直到用户点 ×。
  List<String> openTabs = const [];
  String? currentChapterId;
  bool savingChapter = false;

  /// 写作台内部的页签：正文 / 配音。
  ///
  /// 配音原来是覆盖整页的独立页面 —— 一进去书签栏、章节、工具栏全没了，
  /// 人不知道自己还在哪本书里。收进页签之后，壳不变，只换主区域。
  bool audioTab = false;

  void setAudioTab(bool on) {
    if (audioTab == on) return;
    audioTab = on;
    notifyListeners();
  }

  // 本次请求的上下文构成（引擎装配后回推）
  List<Map<String, dynamic>> contextBlocks = const [];
  int contextChars = 0;
  String lastTask = 'auto';
  List<RunLog> recentRuns = const [];

  final TextEditingController editor = TextEditingController();

  /// 有声小说：配音表、段落音频、播放。跟着"当前书 + 当前章"走，
  /// 换章就整体重建 —— 音频段和正文 offset 是绑死的，混着用会错行。
  late final AudioState audio = AudioState(client: client);

  /// 正文编辑器的焦点：查找跳转后要抢回来，否则选区不滚动
  final FocusNode editorFocus = FocusNode();

  /// 正文编辑器的渲染对象句柄。
  ///
  /// 内联音频/插图的标记要贴在**真实的字符位置**上。用 TextPainter 按同样的
  /// style 再排一遍是行不通的：折行点差一个字，后面整篇都会歪（实测标记
  /// 会跑到别的行、甚至压在字上）。只有 RenderEditable 知道字段自己的排版。
  final GlobalKey<EditableTextState> editorKey = GlobalKey<EditableTextState>();

  /// 正文编辑器的撤销栈（工具栏上的撤销/重做直接调它）
  final UndoHistoryController undoHistory = UndoHistoryController();

  bool generating = false;
  String genBuffer = '';
  String? genError;
  LlmUsage? lastUsage;

  /// Agent 发起、等你确认的全局库写入。非空时界面应当弹授权卡。
  ///
  /// Agent 那边只能拿到票、拿不到 commit，所以它这一轮**写不进去** ——
  /// 这个字段非空意味着"它在等你点头"，不是"它已经写了"。
  Map<String, dynamic>? pendingPermission;
  String? activeModel;

  /// 推理型模型会先吐一长串思维链再出正文（实测首个正文 token 可迟至 24 秒）。
  /// 必须把内容实时显示出来 —— 只显示一个计数，用户等于干等。
  String reasoningBuffer = '';
  int elapsedSec = 0;

  StreamSubscription<LlmEvent>? _sub;
  Timer? _throttle;
  Timer? _ticker;
  Timer? _watch;
  /// 跑完一轮后补刷会话的那次延迟（8s），要被 dispose 收掉
  Timer? _refreshTimer;
  /// 任务进行中「刚写完一章」的延迟刷新。写三章会连续来三次 tool_result，
  /// 不合并的话每次都整本重拉，界面反而卡。
  Timer? _liveRefresh;
  bool _disposed = false;
  bool _pendingNotify = false;

  @override
  void dispose() {
    _disposed = true;
    _watch?.cancel();
    _liveRefresh?.cancel();
    _sub?.cancel();
    _throttle?.cancel();
    _ticker?.cancel();
    _refreshTimer?.cancel();
    _noteTimer?.cancel();
    _autoPoll?.cancel();
    editor.dispose();
    audio.dispose();
    super.dispose();
  }

  /// 每 8 秒摸一次引擎。它可能是被外部杀掉的（换版本、任务管理器、崩溃），
  /// 不轮询的话界面会一直显示「已连接」，直到下一次操作莫名其妙失败。
  ///
  /// 刻意不在 boot() 里自动开：测试会因为没有销毁的周期定时器直接失败。
  /// 由宿主（main / attach）显式调用。
  void startHealthWatch() {
    _watch?.cancel();
    _watch = Timer.periodic(const Duration(seconds: 8), (_) => _checkHealth());
  }

  Future<void> _checkHealth() async {
    if (_disposed || status == EngineStatus.connecting) return;
    final ok = await client.health();
    if (_disposed) return;
    if (!ok && status == EngineStatus.ready) {
      status = EngineStatus.offline;
      statusDetail = '引擎已断开 · ${client.baseUrl}';
      notifyListeners();
    } else if (ok && status == EngineStatus.offline) {
      // 引擎又回来了（用户自己起了一个）→ 自动接上，不用手动点
      await boot();
    }
  }

  void _stopTicker() {
    _ticker?.cancel();
    _ticker = null;
  }

  void _notifyThrottled([Duration window = const Duration(milliseconds: 45)]) {
    _pendingNotify = true;
    _throttle ??= Timer(window, () {
      _throttle = null;
      if (_pendingNotify) {
        _pendingNotify = false;
        notifyListeners();
      }
    });
  }

  List<ModelInfo> get availableModels => [
        for (final p in providers)
          if (p.hasKey)
            for (final m in p.models) m,
      ];

  ProviderInfo? get activeProvider {
    if (activeModel == null) return null;
    final pid = activeModel!.split('/').first;
    for (final p in providers) {
      if (p.id == pid) return p;
    }
    return null;
  }

  Future<void> boot() async {
    status = EngineStatus.connecting;
    statusDetail = '正在连接引擎…';
    notifyListeners();

    final ok = await client.health();
    if (!ok) {
      status = EngineStatus.offline;
      statusDetail = '引擎未启动 · ${client.baseUrl}';
      notifyListeners();
      return;
    }

    status = EngineStatus.ready;
    statusDetail = '引擎已连接 · ${client.baseUrl}';
    await refreshProviders();
    await loadPrefs();
    await loadDrafterModel();
    await refreshTree();
    await loadProjects();
    await loadRuns();
    await loadUsage();
    await refreshContext();
    _readBuildStamp();
    // 启动就打开最近写的那本书：进来是空的，用户会以为"什么都没变"
    if (currentProject == null && projects.isNotEmpty) {
      try {
        await openProject(projects.first.id);
      } catch (e) {
        agentTrace('warn', 'boot 失败：$e');
        // 打不开就停在书库，别挡住启动
      }
    }
    notifyListeners();
  }

  /// 换一条引擎连接并重新握手。旧连接上的流全部取消，避免串数据。
  Future<void> attach(EngineClient next) async {
    _sub?.cancel();
    _sub = null;
    _agentSub?.cancel();
    _agentSub = null;
    generating = false;
    agentRunning = false;
    pipelineRunning = false;
    savingChapter = false;
    client = next;
    audio.client = next;
    status = EngineStatus.connecting;
    statusDetail = '正在连接引擎 · ${next.baseUrl}';
    notifyListeners();
    await boot();
    startHealthWatch();
  }

  void markOffline(String detail) {
    status = EngineStatus.offline;
    statusDetail = detail;
    notifyListeners();
  }

  void markConnecting(String detail) {
    status = EngineStatus.connecting;
    statusDetail = detail;
    notifyListeners();
  }

  Future<void> refreshProviders() async {
    try {
      providers = await client.providers();
      if (activeModel == null && availableModels.isNotEmpty) {
        // 默认模型：优先 deepseek 的 flash。写作是"高频短请求"，
        // 思考型模型（hy4 之类）在这种场景下先烧几千 token 思维链，
        // 用户看到的是"点了没反应"——实测 HY4 在正文任务上 224 秒没出字。
        final m = availableModels.firstWhere(
          (x) => x.id.contains('deepseek') && x.id.contains('flash'),
          orElse: () => availableModels.first,
        );
        // **必须只从有密钥的厂商里挑**。`buddy/deepseek-v4.1-flash` 这类 id
        // 同时被 codebuddy 和 jethub 声明（同一套渠道名），
        // 按字母序 firstWhere 会先命中 codebuddy —— 它没有密钥，
        // 于是每次都报「没有可用的模型」，用户得手动切一次才正常。
        final withKey = providers.where((p) => p.hasKey).toList();
        final owner = (withKey.isEmpty ? providers : withKey).firstWhere(
          (p) => p.models.any((x) => x.id == m.id),
          orElse: () => (withKey.isEmpty ? providers : withKey).first,
        );
        activeModel = '${owner.id}/${m.id}';
      }
      notifyListeners();
    } catch (e) {
      statusDetail = '厂商列表读取失败：$e';
      notifyListeners();
    }
  }

  Future<void> loadDrafterModel() async {
    try {
      final agents = await client.agentModels();
      drafterModel = agents['drafter'] ?? '';
      // 恢复上次选的主模型。存的模型可能已经被删掉，这时才退回默认第一个
      final saved = agents['agent'] ?? '';
      if (saved.isNotEmpty && _modelExists(saved)) activeModel = saved;
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadDrafterModel 失败：$e');
    }
  }

  /// 形如 "jethub/buddy/deepseek-v4.1-flash"：第一段是厂商，其余是模型 id
  bool _modelExists(String ref) {
    final i = ref.indexOf('/');
    if (i <= 0 || i >= ref.length - 1) return false;
    final pid = ref.substring(0, i);
    final mid = ref.substring(i + 1);
    for (final p in providers) {
      if (p.id != pid) continue;
      return p.models.any((m) => m.id == mid);
    }
    return false;
  }

  Future<void> loadPrefs() async {
    try {
      modelPrefs = await client.prefs();
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadPrefs 失败：$e');
      // 旧引擎没有 /v1/prefs：用默认档位，不影响其它功能
      modelPrefs = const {};
    }
  }

  /// 取某个模型的偏好；没设过就返回默认（300K / 不指定推理强度）。
  ModelPref prefOf(String? ref) =>
      (ref == null ? null : modelPrefs[ref]) ?? const ModelPref();

  void selectModel(String ref) {
    if (activeModel == ref) return;
    activeModel = ref;
    notifyListeners();
    // 换了模型，上限也变了，圆饼比例要跟着重算
    refreshContext();
    // 记住这次选择：不然重启后又跳回列表第一个
    unawaited(_rememberAgentModel(ref));
  }

  Future<void> _rememberAgentModel(String ref) async {
    try {
      await client.setAgentModel('agent', ref);
      modelPrefs = await client.prefs();
    } catch (e) {
      agentTrace('warn', '_rememberAgentModel 失败：$e');
      // 存不住顶多下次回到默认，不该打断正在进行的写作
    }
  }

  Future<void> setModelPref(String ref, {String? ctx, String? effort}) async {
    modelPrefs = await client.setModelPref(ref, ctx: ctx, effort: effort);
    notifyListeners();
  }

  Future<void> refreshTree() async {
    try {
      entries = await client.workspaceTree();
      notifyListeners();
    } catch (e) {
      statusDetail = '工作区读取失败：$e';
      notifyListeners();
    }
  }

  Future<void> openFile(String path) async {
    final content = await client.readFile(path);
    editor.text = content;
    openPath = path;
    dirty = false;
    genBuffer = '';
    notifyListeners();
  }

  Future<void> save() async {
    if (openPath == null) return;
    await client.writeFile(openPath!, editor.text);
    dirty = false;
    notifyListeners();
  }

  Future<void> createFile(String path) async {
    await client.createFile(path);
    await refreshTree();
    await openFile(path);
  }

  /// 给选中文字套一层标记（加粗 **、斜体 * 等）。没选中就插入一对空标记并把光标放中间。
  /// 在光标处插入一段文本（插图、引用块这类"整段放进去"的东西）。
  ///
  /// [block] = true 时前后补空行：图片标记粘在句子中间，Markdown 渲染与
  /// 读者理解都会乱，单独成段更稳。
  void insertAtCursor(String snippet, {bool block = false}) {
    final text = editor.text;
    final sel = editor.selection;
    if (!sel.isValid) {
      final sep = text.isEmpty || text.endsWith('\n') ? '' : '\n\n';
      editor.text = '$text$sep$snippet\n';
      editor.selection = TextSelection.collapsed(offset: editor.text.length);
    } else {
      final at = sel.start.clamp(0, text.length);
      var snip = snippet;
      if (block) {
        final before = at == 0 || text[at - 1] == '\n' ? '' : '\n\n';
        final after = at >= text.length || text[at] == '\n' ? '\n' : '\n\n';
        snip = '$before$snippet$after';
      }
      editor.value = TextEditingValue(
        text: text.replaceRange(at, at, snip),
        selection: TextSelection.collapsed(offset: at + snip.length),
      );
    }
    markDirty();
  }

  void wrapSelection(String before, String after) {
    final text = editor.text;
    final sel = editor.selection;
    if (!sel.isValid) {
      editor.text = text + before + after;
      editor.selection = TextSelection.collapsed(
          offset: editor.text.length - after.length);
    } else {
      final start = sel.start.clamp(0, text.length);
      final end = sel.end.clamp(0, text.length);
      final picked = text.substring(start, end);
      final next = text.replaceRange(start, end, '$before$picked$after');
      editor.value = TextEditingValue(
        text: next,
        selection: TextSelection(
          baseOffset: start + before.length,
          extentOffset: start + before.length + picked.length,
        ),
      );
    }
    markDirty();
  }

  /// 给选中的每一行加前缀（引用 >、列表 -、标题 ##）。
  void prefixLines(String prefix) {
    final text = editor.text;
    final sel = editor.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : 0;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final head = text.lastIndexOf('\n', start > 0 ? start - 1 : 0);
    final from = start == 0 ? 0 : (head < 0 ? 0 : head + 1);
    var to = text.indexOf('\n', end);
    if (to < 0) to = text.length;
    final block = text.substring(from, to);
    final lines = block.split('\n').map((l) => '$prefix$l').join('\n');
    editor.value = TextEditingValue(
      text: text.replaceRange(from, to, lines),
      selection: TextSelection(
          baseOffset: from, extentOffset: from + lines.length),
    );
    markDirty();
  }

  /// 查找替换。返回替换了多少处。
  int replaceText(String find, String replace, {bool all = true}) {
    if (find.isEmpty) return 0;
    final text = editor.text;
    if (all) {
      final n = find.allMatches(text).length;
      if (n == 0) return 0;
      editor.text = text.replaceAll(find, replace);
      markDirty();
      return n;
    }
    final sel = editor.selection;
    final from = sel.isValid ? sel.end : 0;
    final idx = text.indexOf(find, from);
    if (idx < 0) return 0;
    editor.value = TextEditingValue(
      text: text.replaceRange(idx, idx + find.length, replace),
      selection: TextSelection.collapsed(offset: idx + replace.length),
    );
    markDirty();
    return 1;
  }

  /// 选中一段并把它滚到可见处（查找跳转用）。
  void selectRange(int start, int len) {
    final text = editor.text;
    final s = start.clamp(0, text.length);
    final e = (start + len).clamp(0, text.length);
    editor.selection = TextSelection(baseOffset: s, extentOffset: e);
    editorFocus.requestFocus();
  }

  /// 打开某章并定位到指定位置。
  Future<void> openChapterAt(String cid, int offset, int len) async {
    await openChapter(cid);
    selectRange(offset, len);
  }

  /// 跟随正文软链接 `[[ch012@她推开那扇门]]`。
  ///
  /// 用**原文片段**当锚点而不是行号：正文一改，行号就废了；片段找不到时
  /// 退到章首，至少人已经站在对的那一章里。
  Future<void> openSoftLink(String target) async {
    if (!target.startsWith('ch')) return;
    final parts = target.split('@');
    final cid = parts.first.trim();
    if (cid.isEmpty) return;
    await openChapter(cid);
    if (parts.length < 2) return;
    final anchor = parts[1].trim();
    if (anchor.isEmpty) return;
    final at = editor.text.indexOf(anchor);
    if (at >= 0) {
      selectRange(at, anchor.length);
    } else {
      selectRange(0, 0);
    }
  }

  /// 整本书查找。
  Future<(int, List<Map<String, dynamic>>)> findInBook(String q) async {
    final pid = currentProject?.id;
    if (pid == null || q.isEmpty) return (0, <Map<String, dynamic>>[]);
    final r = await client.findInBook(pid, q);
    final hits = ((r['hits'] as List?) ?? const [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
    return ((r['total'] as num?)?.toInt() ?? 0, hits);
  }

  /// 段首加两个全角空格（中文首行缩进）。返回改动的段落数。
  static (String, int) indentText(String text) {
    var changed = 0;
    final lines = text.split('\n').map((line) {
      if (line.trim().isEmpty) return line;
      if (line.startsWith('　　')) return line;
      changed++;
      return '　　$line';
    }).join('\n');
    return (lines, changed);
  }

  /// 当前章节首行缩进。
  int indentCurrent() {
    final (next, changed) = indentText(editor.text);
    if (changed == 0) return 0;
    editor.text = next;
    markDirty();
    return changed;
  }

  /// 整本书首行缩进。整本在引擎里一次做完——逐章 HTTP 会把界面拖死。
  Future<(int, int)> indentBook() async {
    final p = currentProject;
    if (p == null) return (0, 0);
    if (dirty) await save();
    final r = await client.transform(p.id, op: 'indent');
    await _afterBookTransform();
    return ((r['hits'] as num?)?.toInt() ?? 0,
        (r['chapters'] as num?)?.toInt() ?? 0);
  }

  /// 整本书替换。
  Future<(int, int)> replaceInBook(String find, String replace) async {
    final p = currentProject;
    if (p == null || find.isEmpty) return (0, 0);
    if (dirty) await save();
    final r = await client.transform(p.id,
        op: 'replace', find: find, replace: replace);
    await _afterBookTransform();
    return ((r['hits'] as num?)?.toInt() ?? 0,
        (r['chapters'] as num?)?.toInt() ?? 0);
  }

  /// 整本改完之后：字数变了、当前章节内容也变了，一起刷新。
  Future<void> _afterBookTransform() async {
    final p = currentProject;
    if (p == null) return;
    currentProject = await client.fetchProject(p.id);
    final cid = currentChapterId;
    if (cid != null) {
      try {
        editor.text = await client.readChapter(p.id, cid);
        dirty = false;
      } catch (e) {
        agentTrace('warn', '_afterBookTransform 失败：$e');
      }
    }
    notifyListeners();
  }

  /// 正文缩放（画布大小）。手机上双指/双击都改这个值 ——
  /// 不直接改 TextField 的 Transform：缩放一个可编辑文本会连带歪掉光标命中。
  double editorZoom = 1.0;

  void setEditorZoom(double z) {
    final next = z.clamp(0.8, 1.8);
    if ((next - editorZoom).abs() < 0.001) return;
    editorZoom = next;
    notifyListeners();
  }

  /// 双击画布：在 100% → 115% → 130% → 85% 之间循环，最后回到 100%。
  void cycleEditorZoom() {
    const steps = [1.0, 1.15, 1.3, 0.85];
    final i = steps.indexOf(double.parse(editorZoom.toStringAsFixed(2)));
    setEditorZoom(steps[(i < 0 ? 0 : i + 1) % steps.length]);
  }

  void markDirty() {
    if (!dirty) {
      dirty = true;
      notifyListeners();
    }
  }

  void insertGenerated({required bool replaceAll}) {
    if (genBuffer.isEmpty) return;
    if (replaceAll) {
      editor.text = genBuffer;
    } else {
      final text = editor.text;
      final sel = editor.selection;
      final at = sel.isValid ? sel.start : text.length;
      editor.text = text.substring(0, at) + genBuffer + text.substring(at);
    }
    dirty = true;
    genBuffer = '';
    notifyListeners();
  }

  /// 丢掉还没插入的草稿。移动端的 AI 面板有「丢弃」按钮，
  /// 没有这个方法就只能靠再生成一次把 genBuffer 覆盖掉。
  void discardGenerated() {
    if (genBuffer.isEmpty && reasoningBuffer.isEmpty) return;
    genBuffer = '';
    reasoningBuffer = '';
    notifyListeners();
  }

  Future<void> generate({
    required String instruction,
    String? model,
    String task = 'auto',
  }) async {
    if (generating) return;
    genBuffer = '';
    genError = null;
    reasoningBuffer = '';
    contextBlocks = const [];
    contextChars = 0;
    elapsedSec = 0;
    lastTask = task;
    // 新的一轮从零起算。不清的话，第一个 usage 事件到达前，
    // 底部三格会先叠上「上一轮」的实时值，看着像凭空多了一截。
    lastUsage = null;
    generating = true;
    notifyListeners();

    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!generating) return;
      elapsedSec++;
      notifyListeners();
    });

    final pid = currentProject?.id ?? '';
    final cid = currentChapterId ?? '';

    // 谁也没传模型时必须落到"当前选的"那个上。
    // 之前这里是 null 一路透到引擎，引擎按候选顺序取第一个 —— 于是面板上写着
    // DeepSeek-Flash、实际发出去的是 jethub.json 里排第一的 hy4，
    // 一次续写跑 179 秒、吐 966KB 思维链（真机上抓到的）。
    final wantModel = (model != null && model.isNotEmpty)
        ? model
        : (drafterModel.isNotEmpty ? drafterModel : (activeModel ?? ''));

    final caps = switch (task) {
      'write' => const ['long_form'],
      'summarize' || 'analyze' || 'chat' => const ['chat'],
      _ => const <String>[],
    };

    // 有项目：上下文交给引擎分层装配（大纲/角色卡/章节摘要/上一章结尾）。
    // 没有项目：退化成草稿模式，只带末尾一段，避免把整篇塞进去。
    String? system;
    String userContent;
    if (pid.isEmpty) {
      final ctx = editor.text.length > 1200
          ? editor.text.substring(editor.text.length - 1200)
          : editor.text;
      system = _writerSystemPrompt();
      userContent = ctx.trim().isEmpty
          ? instruction
          : '【已有正文·末尾片段】\n$ctx\n\n【本次指令】\n$instruction';
    } else {
      userContent = instruction;
    }

    _sub = client
        .streamCompletion(
      messages: [
        {'role': 'user', 'content': userContent},
      ],
      system: system,
      task: task,
      caps: caps,
      model: wantModel.isEmpty ? null : wantModel,
      projectId: pid,
      chapterId: cid,
      temperature: 0.85,
      // 思考型模型（hy4 / deepseek-v4 系列）会先花几千 token 在思维链上：
      // 预算给 4000 时常见结果是 finish=length + 正文 0 字，界面上"点了没反应"。
      // 真机上抓到的第一次失败就是这一条（out=282 全是 reasoning）。
      maxTokens: 12000,
    )
        .listen(
      (event) {
        switch (event.type) {
          case 'delta':
            genBuffer += event.text;
            _notifyThrottled(const Duration(milliseconds: 250));
          case 'reasoning':
            reasoningBuffer += event.text;
            _notifyThrottled(const Duration(milliseconds: 250));
          case 'context':
            contextBlocks = event.blocks;
            contextChars = event.totalChars;
            _notifyThrottled();
          case 'usage':
            lastUsage = event.usage;
            _notifyThrottled();
          case 'permission_required':
            // Agent 只拿到了票，写入还没发生。界面弹卡，用户点头后才 commit。
            pendingPermission = event.data;
            _notifyThrottled();
          case 'error':
            genError = event.message;
            generating = false;
            _stopTicker();
            notifyListeners();
          case 'done':
            generating = false;
            _stopTicker();
            notifyListeners();
            loadRuns();
            loadUsage();
        }
      },
      onError: (Object e) {
        genError = e.toString();
        generating = false;
        _stopTicker();
        notifyListeners();
      },
      onDone: () {
        if (generating) {
          generating = false;
          _stopTicker();
          notifyListeners();
        }
      },
    );
  }

  void cancelGenerate() {
    _sub?.cancel();
    _sub = null;
    generating = false;
    _stopTicker();
    notifyListeners();
  }

  // ---- Agent：一句话下去，模型自己查、自己改 ----

  List<AgentEvent> agentSteps = [];

  /// 当前真实步数：取最近一条带 step 的事件。
  /// 不能用 agentSteps.length —— 一步会推好几条事件（调用 + 结果），
  /// 而且万一有逐字事件漏进来，长度会瞬间飙到上千。
  int get liveStep {
    for (final e in agentSteps.reversed) {
      if (e.step > 0) return e.step;
    }
    return agentSteps.isEmpty ? 1 : 1;
  }
  bool agentRunning = false;
  String agentResult = '';
  /// 思维链增量（只在面板上以极淡的灰字滚动展示）
  String agentReasoning = '';

  /// 子代理的实时输出（`agent@step` 调用 id → 文本）。默认折叠在「执行过程」里。
  /// key 用 call 而不是 agent：同一个资料员一轮里可能被委派四次，
  /// 按 agent 累积只会得到一坨分不清哪次是哪次的内容。
  Map<String, String> subStreams = {};

  /// 子代理的思维链增量。以前引擎发了、客户端直接丢掉了 ——
  /// 子代理「想了 40 秒然后吐 9 个字」这件事，只有这里看得出来。
  Map<String, String> subReasons = {};

  /// 这一轮里有几个子代理是「失败 / 没产出」收场的。
  int get subFailures {
    var n = 0;
    for (final e in agentSteps) {
      if (e.type == 'delegate_done' && subStopIsError(e.stop)) n++;
    }
    return n;
  }

  /// 本轮的每一次委派，按发生顺序。面板上那个「子代理输出」容器直接吃它。
  List<SubAgentRun> get subRuns {
    final out = <String, SubAgentRun>{};
    for (final e in agentSteps) {
      if (e.type == 'delegate_start') {
        final key = e.call.isEmpty ? e.agent : e.call;
        out[key] = SubAgentRun(
          call: key,
          agent: e.agent,
          name: e.name,
          task: e.task,
          step: e.step,
          thinking: subReasons[key] ?? '',
          stream: subStreams[key] ?? '',
        );
      } else if (e.type == 'delegate_done') {
        final key = e.call.isEmpty ? e.agent : e.call;
        final prev = out[key];
        out[key] = SubAgentRun(
          call: key,
          agent: e.agent.isNotEmpty ? e.agent : (prev?.agent ?? ''),
          name: e.name.isNotEmpty ? e.name : (prev?.name ?? ''),
          task: prev?.task ?? '',
          step: prev?.step ?? e.step,
          thinking: subReasons[key] ?? prev?.thinking ?? '',
          stream: subStreams[key] ?? prev?.stream ?? '',
          result: e.preview,
          stop: e.stop,
          chars: e.chars,
          subSteps: e.steps,
          elapsedMs: e.elapsedMs,
          done: true,
        );
      }
    }
    return out.values.toList();
  }

  /// 本轮 + 已落库历史轮里的所有委派。
  ///
  /// 任务弹窗要能回答「刚才那一轮到底派了什么」—— 一轮结束后现场会被清掉，
  /// 只靠 [subRuns] 就只剩空白。历史轮次只存 `ChatStep`（字段是 detail/label），
  /// 这里做一层薄映射，不新增协议。
  List<SubAgentRun> get allSubRuns {
    final out = <String, SubAgentRun>{};
    for (final t in agentTurns) {
      final byKey = <String, SubAgentRun>{};
      for (final st in t.steps) {
        if (st.type == 'delegate_start') {
          final key = st.body.isNotEmpty ? st.body : st.name;
          byKey[key] = SubAgentRun(
            call: key,
            agent: st.name,
            name: st.label.isNotEmpty ? st.label : st.name,
            task: st.detail,
          );
        } else if (st.type == 'delegate_done') {
          final key = st.body.isNotEmpty ? st.body : st.name;
          final prev = byKey[key];
          byKey[key] = SubAgentRun(
            call: key,
            agent: st.name.isNotEmpty ? st.name : (prev?.agent ?? ''),
            name: st.label.isNotEmpty ? st.label : (prev?.name ?? ''),
            task: prev?.task ?? '',
            chars: st.chars,
            result: st.detail,
            done: true,
          );
        }
      }
      for (final e in byKey.entries) {
        out['${t.id}#${e.key}'] = e.value;
      }
    }
    for (final r in subRuns) {
      out[r.call] = r;
    }
    return out.values.toList();
  }

  /// 停止原因里出现这些词 = 它其实没干活，不是「查完了」。
  static bool subStopIsError(String stop) {
    if (stop.isEmpty) return false;
    const words = ['失败', '异常', '没有产出', '报错', '中断'];
    return words.any((w) => stop.contains(w));
  }

  /// 上一轮主模型看到的上下文构成（圆饼用）
  List<Map<String, dynamic>> contextParts = const [];
  int contextUsed = 0;
  int contextActual = 0;
  int contextLimit = 0;

  /// 正文写作（drafter）单独指定的模型；空 = 跟随主模型
  String drafterModel = '';

  /// 工具栏上那行短暂的操作回执（不弹框，2.5 秒后自己消失）
  String toolbarNote = '';
  Timer? _noteTimer;

  void note(String text) {
    toolbarNote = text;
    notifyListeners();
    _noteTimer?.cancel();
    _noteTimer = Timer(const Duration(milliseconds: 2500), () {
      toolbarNote = '';
      notifyListeners();
    });
  }

  /// 上次真实用量属于哪个项目：换书就不能再拿它当"实测"
  String _contextPid = '';
  String? agentError;
  /// 本轮因预算/无进展/步数保险丝停下时的原因（正常结束为空）
  String agentStopped = '';

  /// 这一轮用户说了什么。面板要把它画成对话气泡，切页面回来也不能丢。
  String agentInstruction = '';

  /// 本项目的历史会话（落盘在引擎侧，换项目/重启都在）。
  List<ChatTurn> agentTurns = const [];
  StreamSubscription<AgentEvent>? _agentSub;

  /// 引擎发来的桌宠动作（LLM 通过 pet_act 工具触发）。
  /// 状态层不懂怎么演，只把它转给外壳 —— 外壳持有 brain。
  void Function(String routine, String text)? onPetCue;

  /// 一轮结束时把她的完整回复交给外壳 —— 气泡说的话从这里面取，
  /// 不再另外找模型编。
  void Function(String reply)? onPetReply;

  /// 引擎给的她的状态（情绪/亲密度/刚说的那句）。客户端不猜，只消费。
  void Function(String mood, String line, int affinity)? onCharacter;

  /// 逻辑像素下的窗口宽高。
  Map<String, num> _viewport() {
    try {
      final v = WidgetsBinding.instance.platformDispatcher.views.first;
      final dpr = v.devicePixelRatio == 0 ? 1.0 : v.devicePixelRatio;
      return {
        'w': (v.physicalSize.width / dpr).round(),
        'h': (v.physicalSize.height / dpr).round(),
      };
    } catch (e) {
      agentTrace('warn', 'Function 失败：$e');
      return const {};
    }
  }

  Future<void> runAgentTask(String instruction) async {
    final p = currentProject;
    if (p == null || agentRunning) return;
    if (instruction.trim().isEmpty) return;

    agentInstruction = instruction.trim();
    agentTrace('switch', '清空上一本书的现场 pid=$pid');
    agentSteps = [];
    agentResult = '';
    agentReasoning = '';
    subStreams = {};
    subReasons = {};
    contextParts = const [];
    contextUsed = 0;
    contextActual = 0;
    contextLimit = 0;
    usageTotal = const {};
    usageByModel = const [];
    agentError = null;
    agentStopped = '';
    // 上一轮是流水线的话，把它的输出清掉，面板里只留当前这一轮
    pipelineEvents = [];
    pipelineError = null;
    // 这一轮的实时用量从零起算；不清会把上一轮的值叠在账本上
    lastUsage = null;
    agentRunning = true;
    elapsedSec = 0;
    agentTrace('start', 'project=${p.id} 指令=${instruction.trim().length}字');
    notifyListeners();

    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!agentRunning) return;
      elapsedSec++;
      notifyListeners();
    });

    _agentSub = client
        .runAgent(
      projectId: p.id,
      instruction: instruction,
      model: activeModel ?? '',
      chapterId: currentChapterId ?? '',
      allowDangerous: allowDangerous,
      // 档位在这里落地：预算决定一次能跑多少 token，推理强度决定 payload 里带不带 effort
      tokenBudget: prefOf(activeModel).budget,
      reasoningEffort: prefOf(activeModel).effort,
      // 把窗口尺寸一并送过去：画 mermaid 时要按画布实际宽度排，
      // 否则它会排一条横向 12 节点的流程，挤成一片。
      viewport: _viewport(),
    )
        .listen(
      (ev) {
        // 增量正文不进步骤列表：那是逐字的，进来会把时间线刷爆
        if (ev.type == 'delta') {
          agentResult += ev.content;
          _notifyThrottled(const Duration(milliseconds: 250));
          return;
        }
        if (ev.type == 'reasoning') {
          agentReasoning += ev.content;
          _notifyThrottled();
          return;
        }
        // 引擎每一步都会推一次「本次运行累计用量」。以前这里只认 final，
        // 于是整个长任务期间底部三格是 0，跑完才一次性跳上去 ——
        // 看起来像"任务进行中不计费"。
        if (ev.type == 'usage') {
          if (ev.usage != null) {
            lastUsage = ev.usage;
            _notifyThrottled();
          }
          return;
        }
        // **通道拦截后，上一轮的半截正文要清掉**。
        //
        // 不然重试结果会接在那半截后面，看起来像同一段话说两遍 ——
        // 用户截图里的「割裂」有一半是这么来的：一段计划 + 一句英文，
        // 紧跟又是另一段计划。半截本来就不该算产出。
        if (ev.type == 'gate_retry') {
          final n = agentResult.trim().length;
          if (n > 0) {
            agentResult = '';
            toolbarNote = '通道拦截：已丢弃半截输出 $n 字，换模型重试';
          }
          _notifyThrottled();
          return;
        }
        if (ev.type == 'context') {
          contextParts = ev.parts;
          contextUsed = ev.used;
          contextActual = ev.actual;
          contextLimit = ev.limit;
          // 面板「上下文构成」读的是这两个。以前 Agent 通道从不发 context
          // 事件，那一块只能显示写死的「由 Agent 自带」。
          contextBlocks = ev.parts;
          contextChars = ev.chars;
          _notifyThrottled();
          return;
        }
        if (ev.type == 'character') {
          onCharacter?.call(ev.mood, ev.lastLine, ev.affinity);
          return;
        }
        if (ev.type == 'pet') {
          onPetCue?.call(ev.name, ev.content);
          return;
        }
        if (ev.type == 'sub_delta') {
          final key = ev.call.isEmpty ? ev.agent : ev.call;
          final prev = subStreams[key] ?? '';
          // 子代理可能写很长，界面上只留尾部一段（完整内容在 delegate_done 里）
          subStreams = {...subStreams, key: (prev + ev.content)};
          _notifyThrottled();
          return;
        }
        if (ev.type == 'sub_reasoning') {
          final key = ev.call.isEmpty ? ev.agent : ev.call;
          final prev = subReasons[key] ?? '';
          subReasons = {...subReasons, key: (prev + ev.content)};
          _notifyThrottled();
          return;
        }
        // 「跑到一半停下」必须说清原因，否则界面就是「突然不动了」。
        if (ev.type == 'stopped') {
          agentStopped = ev.stopped.isEmpty ? '已停止' : ev.stopped;
          agentSteps = [...agentSteps, ev];
          agentRunning = false;
          _stopTicker();
          notifyListeners();
          _afterAgent();
          return;
        }
        // 写正文的工具一返回就补一次刷新：目录与正文页以前只在「整轮结束」
        // 才更新，写三章的长任务里，界面整段时间都是空的（用户会以为没写）。
        if (ev.type == 'tool_result' && _writeToolNames.contains(ev.name)) {
          _scheduleLiveRefresh();
        }
        agentSteps = [...agentSteps, ev];
        if (ev.type == 'final') {
          agentResult = ev.content;
          agentStopped = ev.stopped;
          if (ev.usage != null) lastUsage = ev.usage;
          agentRunning = false;
          _stopTicker();
          notifyListeners();
          onPetReply?.call(agentResult);
          _afterAgent();
        } else if (ev.type == 'error') {
          agentError = ev.message;
          agentRunning = false;
          _stopTicker();
          notifyListeners();
          // **出错也要收尾**：它可能已经 write_chapter 写进去了几段，
          // 不重读的话编辑器还停在旧正文 —— 用户看到「已写入 N 字」但页面没变。
          _afterAgent();
        } else if (ev.type == 'budget_exceeded') {
          // 预算耗尽不是「正常结束」：要像错误一样说清楚，否则界面静默停住
          agentError = ev.message.isEmpty ? '本次运行超出 token 上限，已停止' : ev.message;
          agentRunning = false;
          _stopTicker();
          notifyListeners();
          onPetReply?.call(agentResult);
          _afterAgent();
        } else if (ev.type == 'tool_call' || ev.type == 'tool_result') {
          // 工具事件**不走 45ms 节流**：模型一次会返回 8–10 个并行工具调用，
          // 节流会把它们压成同一帧 —— 界面上就成了「跑了几十秒，然后突然
          // 爆出一整串」。逐个刷，用户才看得见进度。
          notifyListeners();
          // 写完一段就重读当前章：跑十分钟后界面还是旧正文，是最容易被
          // 当成「它根本没写」的错觉。
          if (ev.type == 'tool_result' && ev.name == 'write_chapter') {
            unawaited(_refreshCurrentChapter());
          }
        } else {
          _notifyThrottled();
        }
      },
      onError: (Object e) {
        agentError = e.toString();
        agentRunning = false;
        _stopTicker();
        notifyListeners();
      },
      onDone: () {
        if (agentRunning) {
          agentRunning = false;
          _stopTicker();
          notifyListeners();
        }
      },
    );
  }

  /// Agent 改过项目文件后，把界面同步到最新状态。
  /// 只把当前章的正文从磁盘读回来。工具写完一段就靠这个刷新。
  Future<void> _refreshCurrentChapter() async {
    final pid = currentProject?.id;
    final cid = currentChapterId;
    if (pid == null || cid == null) return;
    try {
      final text = await client.readChapter(pid, cid);
      if (editor.text == text) return;
      editor.text = text;
      dirty = false;
      notifyListeners();
    } catch (e) {
      agentTrace('warn', '_refreshCurrentChapter 失败：$e');
      // 章节可能被删，忽略
    }
  }

  /// 会改动章节结构的工具：它们返回后目录可能已经变了。
  static const Set<String> _writeToolNames = {
    // 骨架一次会建出十几章，目录必须立刻刷 —— 否则用户看着空目录等半天
    'scaffold_book',
    'write_chapter',
    'write_chapters',
    'create_chapter',
    'add_chapter',
    'delete_chapter',
    'rename_chapter',
  };

  /// 任务进行中的刷新：合并 1.2 秒内的多次写入，只做「重拉目录 + 重读当前章」。
  ///
  /// 不动 agentSteps / 会话：这一轮还没结束，进列表会变成半轮 + 完整轮两份。
  void _scheduleLiveRefresh() {
    _liveRefresh?.cancel();
    _liveRefresh = Timer(const Duration(milliseconds: 1200), () async {
      if (!agentRunning || _disposed) return;
      try {
        await reloadCurrentProject();
        // 正文只在「用户没在编辑」时覆盖：正在打字时抢 editor 会吞掉输入。
        // 而且内容没变就不动 —— 赋值会把光标和滚动位置重置，读到一半被拽回顶部
        // 比晚几秒更新更难受。
        final p = currentProject;
        final cid = currentChapterId;
        if (p != null && cid != null && !dirty) {
          try {
            final fresh = await client.readChapter(p.id, cid);
            if (fresh != editor.text) {
              final sel = editor.selection;
              editor.text = fresh;
              if (sel.isValid) {
                editor.selection = TextSelection(
                  baseOffset: sel.baseOffset.clamp(0, fresh.length),
                  extentOffset: sel.extentOffset.clamp(0, fresh.length),
                );
              }
            }
          } catch (_) {
            // 这一章可能刚被删/改名，忽略
          }
        }
      } catch (e) {
        agentTrace('warn', '进行中刷新失败：$e');
      }
    });
  }

  Future<void> _afterAgent() async {
    _liveRefresh?.cancel();
    // **不要**在这里丢现场。落库的是 instruction/answer/用量，
    // 那串「调了哪些工具、卡在哪一步」只活在内存里 —— 切走再回来就没了。
    // 现场在切走时被 _stashPanel 收好，切回来由 _restorePanel 放回去。
    final ins = agentInstruction.trim();
    agentTrace('done', 'ins=${ins.length}字 turns=${agentTurns.length} steps=${agentSteps.length}');
    await reloadCurrentProject();
    final pid = currentProject?.id;
    final cid = currentChapterId;
    if (pid != null && cid != null) {
      try {
        editor.text = await client.readChapter(pid, cid);
        dirty = false;
      } catch (e) {
        agentTrace('warn', '_afterAgent 失败：$e');
        // 章节可能被删，忽略
      }
    }
    await loadRuns();
    await loadUsage();
    loadTraces();
    await loadChat();
    // 这一轮已经进会话了，就把「正在显示的这一轮」清掉，避免同一轮出现两次
    if (agentTurns.isNotEmpty && agentTurns.last.instruction.trim() == ins) {
      agentSteps = const [];
      agentResult = '';
      agentInstruction = '';
      agentStopped = '';
    }
    // 跑完把上下文快照刷成最新（保留圆饼，不要清零）
    await refreshContext();
    notifyListeners();

    // 积分结算是后台异步的（要打上游读一次余额，通常几秒），这里补一次延迟刷新，
    // 让「· 积分 −N」自己出现，不用用户手动切页才看到。
    //
    // 必须存成字段并在 dispose 里取消：以前是裸的 `Future.delayed`，
    // 关闭窗口 / 切项目后这条还会醒来，去动一个已经 dispose 的 ChangeNotifier；
    // 测试里也会以「A Timer is still pending」的形式炸掉不相干的用例。
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(seconds: 8), () {
      if (_disposed) return;
      loadChat();
    });
  }

  void cancelAgent() {
    agentTrace('cancel', 'steps=${agentSteps.length} ins=${agentInstruction.length}字');
    _agentSub?.cancel();
    _agentSub = null;
    agentRunning = false;
    _stopTicker();
    notifyListeners();
  }

  /// 拉本项目的历史会话。旧引擎没有这个接口时静默跳过，不影响对话。
  Future<void> loadChat() async {
    final p = currentProject;
    if (p == null) {
      agentTurns = const [];
      return;
    }
    final want = p.id;
    try {
      final got = await client.chat(want);
      if (currentProject?.id != want) return;
      agentTurns = got;
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadChat 失败：$e');
      // 忽略：没有会话接口时保持界面现状
    }
  }

  /// 删掉一轮会话（界面上的 ✕）。失败时抛出，由调用方提示。
  Future<void> deleteAgentTurn(String turnId) async {
    final p = currentProject;
    if (p == null) return;
    await client.deleteChatTurn(p.id, turnId);
    agentTurns = agentTurns.where((t) => t.id != turnId).toList();
    notifyListeners();
  }

  // ---------------------------------------------------------------- 自动写作任务

  /// 当前这本书正在跑（或刚跑完）的自动写作任务。
  Map<String, dynamic>? autoTask;
  bool autoRunning = false;
  String autoNote = '';
  Timer? _autoPoll;

  /// 一句话 + 章数交给引擎，之后就不管了。
  ///
  /// 它跑在引擎的 JobQueue 里，不占 Agent 那条 SSE —— 所以**对话照样能用**，
  /// 这也是「后台跑、人干别的」在界面上的落点（`_busy` 刻意不含它）。
  Future<void> startAutoWrite(String goal, {int chapters = 3}) async {
    final p = currentProject;
    final g = goal.trim();
    if (p == null || g.isEmpty || autoRunning) return;
    autoNote = '';
    try {
      final res = await client.createAutoTask(p.id,
          goal: g, chapters: chapters, model: activeModel ?? '');
      final t = res['task'];
      if (t is! Map) throw StateError('引擎没有返回任务');
      autoTask = t.cast<String, dynamic>();
      autoRunning = true;
      notifyListeners();
      _pollAuto(p.id, '${autoTask!['id']}');
    } catch (e) {
      autoNote = '启动失败：$e';
      notifyListeners();
    }
  }

  /// 续跑没过的节点。断电、关窗之后回来点这个。
  Future<void> resumeAutoWrite() async {
    final p = currentProject;
    final t = autoTask;
    if (p == null || t == null || autoRunning) return;
    try {
      final res = await client.resumeAutoTask(p.id, '${t['id']}',
          model: activeModel ?? '');
      final nt = res['task'];
      if (nt is Map) autoTask = nt.cast<String, dynamic>();
      autoRunning = true;
      autoNote = '';
      notifyListeners();
      _pollAuto(p.id, '${t['id']}');
    } catch (e) {
      autoNote = '续跑失败：$e';
      notifyListeners();
    }
  }

  void dismissAutoTask() {
    _autoPoll?.cancel();
    _autoPoll = null;
    autoRunning = false;
    autoTask = null;
    autoNote = '';
    notifyListeners();
  }

  void _pollAuto(String pid, String tid) {
    _autoPoll?.cancel();
    _autoPoll = Timer.periodic(const Duration(seconds: 2), (timer) async {
      if (currentProject?.id != pid) {
        timer.cancel();
        autoRunning = false;
        return;
      }
      try {
        final res = await client.autoTask(pid, tid);
        final t = res['task'];
        if (t is! Map) return;
        autoTask = t.cast<String, dynamic>();
        final phase = '${autoTask!['phase']}';
        if (phase == 'done' || phase == 'failed' || phase == 'awaiting') {
          timer.cancel();
          _autoPoll = null;
          autoRunning = false;
          autoNote = switch (phase) {
            'done' => '写完了，去看看',
            'awaiting' => '部分完成',
            _ => '有节点没过，可以续跑',
          };
          // 写完了要把章节列表和当前正文刷一遍，否则界面上看不到新章
          await _afterBookTransform();
        }
        notifyListeners();
      } catch (e) {
        agentTrace('warn', '_pollAuto 失败：$e');
        // 单次轮询失败不打断：引擎可能正在写盘
      }
    });
  }

  /// 导出整本书为 Markdown，返回文件路径。
  Future<String> exportBook({String format = 'txt'}) async {    final p = currentProject;
    if (p == null) throw StateError('还没有打开的书');
    return client.exportBook(p.id, format: format);
  }

  Future<bool> clearAgentChat() async {
    final p = currentProject;
    if (p == null) return false;
    try {
      await client.clearChat(p.id);
    } catch (e) {
      agentTrace('warn', 'clearAgentChat 失败：$e');
      return false;
    }
    agentTurns = const [];
    agentSteps = const [];
    agentResult = '';
    agentError = null;
    agentInstruction = '';
    _panelSnaps.remove(p.id);
    notifyListeners();
    return true;
  }

  // ---- 项目：一书一目录，切换时整体替换，绝不互相串数据 ----

  Future<void> loadProjects() async {
    try {
      projects = await client.projects();
      notifyListeners();
    } catch (e) {
      statusDetail = '项目列表读取失败：$e';
      notifyListeners();
    }
  }

  /// 关掉一个项目标签。
  ///
  /// 关的是当前这本时，优先切到它右边那个（跟浏览器的习惯一致），
  /// 右边没有了就切左边；全关光就停在书架页。
  Future<void> closeProjectTab(String pid) async {
    _panelSnaps.remove(pid);
    final i = openTabs.indexOf(pid);
    if (i < 0) return;
    final next = <String>[...openTabs]..removeAt(i);
    openTabs = next;
    if (currentProject?.id != pid) {
      notifyListeners();
      return;
    }
    if (next.isEmpty) {
      notifyListeners();
      return;
    }
    await openProject(next[i < next.length ? i : next.length - 1]);
  }

  /// 每个标签页的 Agent 面板现场。
  ///
  /// 切标签走的是 openProject，它会把面板清空再按新书重载；不存一份的话，
  /// 切走再切回来，刚才那一段对话（尤其还没落库的半轮）就没了 ——
  /// 用户看到的是"消息丢了"，其实是换书时被清掉了。
  final Map<String, _PanelSnap> _panelSnaps = {};

  void _stashPanel(String? pid) {
    if (pid == null) return;
    _panelSnaps[pid] = _PanelSnap(
      steps: agentSteps,
      result: agentResult,
      reasoning: agentReasoning,
      instruction: agentInstruction,
      error: agentError,
      stopped: agentStopped,
      subStreams: subStreams,
      subReasons: subReasons,
      contextParts: contextParts,
      contextUsed: contextUsed,
      contextActual: contextActual,
      contextLimit: contextLimit,
    );
  }

  /// 切回这本书：把现场放回去。{@link loadChat} 拉的是**已落库**的轮次，
  /// 这里补的是它拿不到的那半轮（正在跑 / 被切走掐掉 / 输出不完整）。
  void _restorePanel(String pid) {
    final s = _panelSnaps[pid];
    if (s == null) return;
    agentSteps = s.steps;
    agentResult = s.result;
    agentReasoning = s.reasoning;
    agentInstruction = s.instruction;
    agentError = s.error;
    agentStopped = s.stopped;
    subStreams = s.subStreams;
    subReasons = s.subReasons;
    contextParts = s.contextParts;
    contextUsed = s.contextUsed;
    contextActual = s.contextActual;
    contextLimit = s.contextLimit;
  }

  /// **从引擎的进程级台账恢复现场**。
  ///
  /// 与 [_restorePanel] 的区别：那个是 Flutter 内存快照，进程一重启就没了；
  /// 这里读的是引擎写盘的 `agent/jobs/*.json`，切界面/重启界面都接得回来。
  /// 只恢复**引擎说还在跑**的那一轮 —— 已结束的轮次走 loadChat()。
  Future<void> restoreActiveJob(String pid) async {
    try {
      final data = await client.agentJobs(pid);
      final active = data['active'];
      if (active is! Map) return;
      if (currentProject?.id != pid) return;
      final m = active.cast<String, dynamic>();
      final status = '${m['status'] ?? ''}';
      final ins = '${m['instruction'] ?? ''}';
      if (ins.isEmpty) return;

      final rows = ((m['steps'] as List?) ?? [])
          .map((e) => AgentEvent.fromJson((e as Map).cast<String, dynamic>()))
          .toList();

      // **running 不等于"我能接回那条流"**：引擎的 SSE 是进程内的一次性连接，
      // 这边重启/切走后订阅已经没了。以前这里把 agentRunning 设回 true，
      // 但没有任何 `_agentSub` —— 用户发新指令被 `if (agentRunning) return`
      // 静默丢掉，任务却永远不会结束。所以只在**本进程确实还有订阅**时
      // 才保留 running；否则明确标成 interrupted，让用户能重发。
      final weOwnTheStream = _agentSub != null && agentRunning;
      if (status == 'running' && !weOwnTheStream) {
        agentInstruction = ins;
        agentRunning = false;
        agentStopped = '这一轮在引擎里标为进行中，但界面与它的连接已断开。'
            '已恢复 ${rows.length} 步现场；可照原指令重发（已有正文的章会自动跳过）。';
        agentError = null;
        agentSteps = rows;
        agentResult = '${m['result'] ?? ''}';
        agentTrace('resume', 'detached job=${m['id']} steps=${rows.length}');
        notifyListeners();
        return;
      }

      if (status == 'running' && weOwnTheStream) {
        // 订阅还在：补齐现场，不动 agentRunning。
        if (agentInstruction.isEmpty) agentInstruction = ins;
        if (agentSteps.isEmpty) agentSteps = rows;
        agentTrace('resume', 'attached job=${m['id']}');
        notifyListeners();
        return;
      }

      // 已中断 / 已结束的遗留任务：把「断在这里」写进现场。
      if (status == 'interrupted' &&
          agentSteps.isEmpty &&
          agentInstruction.isEmpty) {
        agentInstruction = ins;
        agentRunning = false;
        agentStopped = '${m['stop'] ?? m['status']}';
        agentSteps = rows;
        agentResult = '${m['result'] ?? ''}';
        agentTrace('resume', 'interrupted job=${m['id']} steps=${agentSteps.length}');
        notifyListeners();
      }
    } catch (e) {
      agentTrace('warn', 'restoreActiveJob 失败：$e');
    }
  }

  Future<void> openProject(String pid) async {
    // 切书之前必须掐掉上一本书还在跑的流。
    // 不掐的话：面板会继续显示上一本的执行过程（界面上就是"赘婿的标题 +
    // 春深的内容"），而新指令会因为 agentRunning 仍为 true 被静默丢掉。
    // 只有**换书**才掐流。切页面时界面会重新打开同一本书，
    // 若这里无条件 cancel，正在跑的任务就会被"自己人"杀掉 ——
    // 用户看到的就是"切个界面任务没了"。
    if (agentRunning && pid != currentProject?.id) cancelAgent();
    if (pipelineRunning && pid != currentProject?.id) cancelPipeline();
    // 清空之前先把现场收进这个标签页的水位线里。
    // 同一本书被重新打开（比如从书架又点进来）也要存 —— 否则那次刷新
    // 会把面板擦掉，用户看到的就是「换个入口，对话没了」。
    _stashPanel(currentProject?.id);
    agentTrace('open', 'pid=$pid running=$agentRunning steps=${agentSteps.length}');

    final p = await client.fetchProject(pid);
    currentProject = p;
    if (!openTabs.contains(pid)) openTabs = [...openTabs, pid];
    currentChapterId = null;
    openPath = null;
    editor.text = '';
    audio.bind(p.id, null);
    genBuffer = '';
    genError = null;
    reasoningBuffer = '';
    contextBlocks = const [];
    contextChars = 0;
    dirty = false;
    lastTask = 'auto';
    contextParts = const [];
    contextUsed = 0;
    contextActual = 0;
    contextLimit = 0;
    // 切项目必须把这些一起清掉，否则界面上会看到上一本书的
    // 运行轨迹、体检结果、影响分析 —— 数据没错，但挂错了项目。
    traces = const [];
    snapshots = const [];
    healthReport = null;
    impactReport = null;
    agentTrace('switch', '清空上一本书的现场 pid=$pid');
    agentSteps = [];
    agentResult = '';
    agentReasoning = '';
    subStreams = {};
    subReasons = {};
    contextParts = const [];
    contextUsed = 0;
    contextActual = 0;
    contextLimit = 0;
    agentError = null;
    agentStopped = '';
    agentInstruction = '';
    agentTurns = const [];
    notifyListeners();
    loadTraces();
    // 先把上一次离开时的现场放回去，再用服务器上的轮次覆盖已落库的部分
    _restorePanel(p.id);
    // **最后从引擎台账接一次**：内存快照只能救同一进程内的切书，
    // 引擎重启后只有这份盘上的台账还在。
    unawaited(restoreActiveJob(p.id));
    loadChat();
    loadUsage();
    refreshContext();
    // 打开一本书却停在"没有打开的稿件"，用户会以为书是空的。
    // 自动落在最后一章（也就是上次写到的地方）。
    if (p.chapters.isNotEmpty && currentChapterId == null) {
      try {
        await openChapter(p.chapters.last.id);
      } catch (e) {
        agentTrace('warn', 'app_state 失败：$e');
        // 打不开就停在空编辑器，别挡住整本书
      }
    }
  }

  Future<ProjectInfo> createProject(String title, String premise) async {
    final p = await client.createProject(title, premise);
    projects = [p, ...projects.where((x) => x.id != p.id)];
    await openProject(p.id);
    return p;
  }

  /// 重新算一次上下文构成（没在跑的时候用）。
  /// `300k` / `1m` / `128000` → 数字。用户设的窗口比模型声明优先。
  int _ctxTokens(String s) {
    final t = s.trim().toLowerCase();
    if (t.isEmpty) return 0;
    final m = RegExp(r'^([\d.]+)\s*([km]?)$').firstMatch(t);
    if (m == null) return 0;
    final n = double.tryParse(m.group(1)!) ?? 0;
    final unit = m.group(2) ?? '';
    final v = unit == 'k' ? n * 1000 : (unit == 'm' ? n * 1000000 : n);
    return v.round();
  }

  Future<void> refreshContext() async {
    final pid = currentProject?.id;
    if (pid == null || agentRunning) return;
    try {
      final data = await client.contextUsage(pid, activeModel ?? '',
          ctx: _ctxTokens(prefOf(activeModel).ctx));
      final parts = ((data['parts'] as List?) ?? const [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList();
      final actual = (data['actual'] as num?)?.toInt() ?? 0;
      contextParts = parts;
      contextUsed = (data['used'] as num?)?.toInt() ?? 0;
      // 同一本书保留上一次真实 prompt_tokens；换书就退回估算
      if (actual > 0) {
        contextActual = actual;
        _contextPid = pid;
      } else if (_contextPid != pid) {
        contextActual = 0;
        _contextPid = pid;
      }
      contextLimit = (data['limit'] as num?)?.toInt() ?? 0;
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'refreshContext 失败：$e');
      // 算不出来不影响使用
    }
  }

  /// 给正文写作子代理单独指定模型（空 = 跟随主模型）。
  Future<void> setDrafterModel(String ref) async {
    await client.setAgentModel('drafter', ref);
    drafterModel = ref;
    notifyListeners();
  }

  /// 改书名。改完 id 会变，当前打开的书要跟着切过去。
  /// 删书。引擎那边是**移进回收站**（`<home>/trash`），不是硬删。
  Future<void> deleteProject(String pid) async {
    await client.deleteProject(pid);
    agentTurns = const [];
    agentSteps = const [];
    agentResult = '';
    if (currentProject?.id == pid) {
      currentProject = null;
      currentChapterId = null;
      editor.text = '';
      dirty = false;
      audio.bind(null, null);
    }
    await loadProjects();
    notifyListeners();
  }

  // ---- 封面 / 图片库 ----

  Future<void> setProjectCover(String pid, String path) async {
    await client.setProjectCover(pid, path);
    await loadProjects();
    if (currentProject?.id == pid) {
      currentProject = await client.fetchProject(pid);
    }
    notifyListeners();
  }

  Future<void> removeProjectCover(String pid) async {
    await client.removeProjectCover(pid);
    await loadProjects();
    if (currentProject?.id == pid) {
      currentProject = await client.fetchProject(pid);
    }
    notifyListeners();
  }

  Future<List<Map<String, dynamic>>> projectImages(String pid) =>
      client.projectImages(pid);

  Future<List<Map<String, dynamic>>> addProjectImages(
      String pid, List<String> paths) async {
    final out = <Map<String, dynamic>>[];
    for (final p in paths) {
      final r = await client.addProjectImage(pid, p);
      final img = r['image'];
      if (img is Map) out.add(img.cast<String, dynamic>());
    }
    notifyListeners();
    return out;
  }

  Future<void> deleteProjectImage(String pid, String id) async {
    await client.deleteProjectImage(pid, id);
    notifyListeners();
  }

  Future<void> setCoverFromImage(String pid, String id) async {
    await client.setCoverFromImage(pid, id);
    await loadProjects();
    if (currentProject?.id == pid) {
      currentProject = await client.fetchProject(pid);
    }
    notifyListeners();
  }

  Future<void> renameProject(String pid, String title) async {
    final updated = await client.renameProject(pid, title);
    await loadProjects();
    if (currentProject?.id == pid) {
      await openProject(updated.id);
    }
    notifyListeners();
  }

  /// 删一章。正在编辑的就是它时，清空编辑器。
  Future<void> deleteChapter(String cid) async {
    final p = currentProject;
    if (p == null) return;
    await client.deleteChapter(p.id, cid);
    if (currentChapterId == cid) {
      currentChapterId = null;
      editor.text = '';
      openPath = null;
      dirty = false;
    }
    currentProject = await client.fetchProject(p.id);
    notifyListeners();
    refreshTree();
  }

  Future<void> addChapter(String title) async {
    final p = currentProject;
    if (p == null) return;
    final ch = await client.addChapter(p.id, title);
    currentProject = await client.fetchProject(p.id);
    projects = [currentProject!, ...projects.where((x) => x.id != p.id)];
    await openChapter(ch.id);
  }

  Future<void> openChapter(String cid) async {
    final p = currentProject;
    if (p == null) return;
    final text = await client.readChapter(p.id, cid);
    editor.text = text;
    currentChapterId = cid;
    openPath = null;
    dirty = false;
    // 配音与章节是绑定的：换章必须重挂，否则内联音频会挂在上一章的位置上。
    audio.bind(p.id, cid);
    genBuffer = '';
    genError = null;
    reasoningBuffer = '';
    contextBlocks = const [];
    contextChars = 0;
    notifyListeners();
    loadSnapshots();
  }

  Future<void> saveCurrent() async {
    final p = currentProject;
    final cid = currentChapterId;
    if (p == null || cid == null) {
      // 没有项目时退回工作区文件保存
      await save();
      return;
    }
    savingChapter = true;
    notifyListeners();
    try {
      await client.saveChapter(p.id, cid, editor.text);
      currentProject = await client.fetchProject(p.id);
      projects = [currentProject!, ...projects.where((x) => x.id != p.id)];
      dirty = false;
    } catch (e) {
      statusDetail = '保存失败：$e';
    } finally {
      savingChapter = false;
      notifyListeners();
    }
  }

  // ---- 多 Agent 流水线 ----

  bool pipelineRunning = false;
  List<Map<String, dynamic>> pipelineEvents = [];
  int pipelineDone = 0;
  String? pipelineError;
  StreamSubscription<Map<String, dynamic>>? _pipeSub;

  void cancelPipeline() {
    _pipeSub?.cancel();
    _pipeSub = null;
    pipelineRunning = false;
    _stopTicker();
    notifyListeners();
  }

  // ---- 审阅 ----

  Map<String, dynamic>? reviewResult;
  bool reviewRunning = false;
  String? reviewError;

  Future<void> reviewCurrent() async {
    final p = currentProject;
    final cid = currentChapterId;
    if (p == null || cid == null || reviewRunning) return;
    if (editor.text.trim().length < 200) {
      reviewError = '正文太短，先写满 200 字再审';
      notifyListeners();
      return;
    }
    reviewRunning = true;
    reviewResult = null;
    reviewError = null;
    notifyListeners();
    try {
      // 审之前先把编辑器内容存盘，否则审的是旧稿
      await client.saveChapter(p.id, cid, editor.text);
      dirty = false;
      reviewResult = await client.reviewChapter(p.id, cid);
    } catch (e) {
      reviewError = '$e';
    } finally {
      reviewRunning = false;
      notifyListeners();
    }
  }

  List<Map<String, dynamic>> traces = const [];
  bool allowDangerous = false;
  List<Map<String, dynamic>> snapshots = const [];
  Map<String, dynamic>? healthReport;
  Map<String, dynamic>? impactReport;
  bool healthLoading = false;
  bool impactLoading = false;

  Future<void> loadHealth() async {
    final p = currentProject;
    if (p == null) return;
    final want = p.id;
    healthLoading = true;
    notifyListeners();
    try {
      final got = await client.projectHealth(want);
      if (currentProject?.id != want) return;      // 期间切了项目
      final owner = '${got['project_id'] ?? ''}';
      healthReport = (owner.isEmpty || owner == want) ? got : null;
    } catch (e) {
      healthReport = {'error': '$e'};
    } finally {
      healthLoading = false;
      notifyListeners();
    }
  }

  Future<void> loadImpact() async {
    final p = currentProject;
    final cid = currentChapterId;
    if (p == null || cid == null) return;
    final want = p.id;
    impactLoading = true;
    notifyListeners();
    try {
      final got = await client.chapterImpact(want, cid);
      if (currentProject?.id != want || currentChapterId != cid) return;
      final owner = '${got['project_id'] ?? ''}';
      impactReport = (owner.isEmpty || owner == want) ? got : null;
    } catch (e) {
      impactReport = {'error': '$e'};
    } finally {
      impactLoading = false;
      notifyListeners();
    }
  }

  Future<void> loadSnapshots() async {
    final p = currentProject;
    final cid = currentChapterId;
    if (p == null || cid == null) return;
    try {
      snapshots = await client.snapshots(p.id, cid);
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadSnapshots 失败：$e');
    }
  }

  Future<bool> restoreTo(String stamp) async {
    final p = currentProject;
    final cid = currentChapterId;
    if (p == null || cid == null) return false;
    try {
      await client.restoreSnapshot(p.id, cid, stamp);
      editor.text = await client.readChapter(p.id, cid);
      dirty = false;
      currentProject = await client.fetchProject(p.id);
      await loadSnapshots();
      notifyListeners();
      return true;
    } catch (e) {
      agentTrace('warn', 'restoreTo 失败：$e');
      return false;
    }
  }

  /// 运行轨迹一次拉多少条。面板底部「加载更早」每次 +20。
  ///
  /// 以前写死 12：跑到第三周之后，最早那几次运行就永远看不到了。
  int traceLimit = 12;

  Future<void> loadTraces({int? limit}) async {
    final p = currentProject;
    if (p == null) return;
    if (limit != null && limit > 0) traceLimit = limit;
    final want = p.id;
    try {
      final got = await client.traces(want, limit: traceLimit);
      // 两道校验：请求期间项目被切了，或者响应里的项目对不上 —— 一律丢弃
      if (currentProject?.id != want) return;
      traces = got;
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadTraces 失败：$e');
      // 轨迹拉不到不影响主流程
    }
  }

  void _readBuildStamp() {
    try {
      final sep = Platform.pathSeparator;
      final dir = File(Platform.resolvedExecutable).parent.path;
      final k = File('$dir${sep}data${sep}flutter_assets${sep}kernel_blob.bin');
      final t = k.lastModifiedSync();
      String two(int n) => n.toString().padLeft(2, '0');
      buildStamp = '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
    } catch (e) {
      agentTrace('warn', '_readBuildStamp 失败：$e');
      buildStamp = '';
    }
  }

  Future<void> loadRuns() async {
    try {
      // 跟着当前项目走：面板是「这个项目的请求日志」。
      final pid = currentProject?.id ?? '';
      recentRuns = await client.recentRuns(limit: 30, projectId: pid);
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadRuns 失败：$e');
      // 日志拉不到不影响主流程
    }
  }

  /// 拉**本书**的累计用量（含按模型拆分）。永久保存，不按天数截断。
  Future<void> loadUsage() async {
    final pid = currentProject?.id ?? '';
    if (pid.isEmpty) {
      usageTotal = const {};
      usageByModel = const [];
      return;
    }
    try {
      final data = await client.usage(days: 0, projectId: pid);
      if (currentProject?.id != pid) return;
      usage = data;
      // 引擎的 /v1/usage 返回的是**扁平字段**（input_tokens / output_tokens / …），
      // 没有 `total` 子对象。这里一直只读 data['total'] —— 于是底部那三格
      // 永远是 0，而 usage.jsonl 里明明记着数。
      final total = data['total'];
      usageTotal = total is Map
          ? total.cast<String, dynamic>()
          : <String, dynamic>{
              'inp': (data['input_tokens'] as num?)?.toInt() ??
                  (data['in'] as num?)?.toInt() ??
                  0,
              'outp': (data['output_tokens'] as num?)?.toInt() ??
                  (data['out'] as num?)?.toInt() ??
                  0,
              'cached': (data['cached_tokens'] as num?)?.toInt() ?? 0,
              'calls': (data['calls'] as num?)?.toInt() ?? 0,
            };
      usageByModel = ((data['by_model'] as List?) ?? const [])
          .map((e) => (e as Map).cast<String, dynamic>())
          .toList();
      notifyListeners();
    } catch (e) {
      agentTrace('warn', 'loadUsage 失败：$e');
      // 用量拉不到不影响主流程
    }
  }

  /// 重新拉取当前项目（改完章节设定、角色卡后调用）。
  Future<void> reloadCurrentProject() async {
    final p = currentProject;
    if (p == null) return;
    currentProject = await client.fetchProject(p.id);
    projects = [currentProject!, ...projects.where((x) => x.id != p.id)];
    notifyListeners();
  }

  /// P0 内联提示词；P3 改为从 engine/prompts/zh/ 读取并热加载。
  String _writerSystemPrompt() {
    return '你是中文长篇小说作者。要求：\n'
        '1. 延续已有正文的人称、时态、语气与句子长度习惯，不要突然变华丽或变简陋。\n'
        '2. 只输出小说正文，不要写解释、不要写章节标题、不要用列表。\n'
        '3. 场景要有具体的动作与感官细节，避免总结式叙述。\n'
        '4. 对白符合人物身份，不用书面语。';
  }
}

/// 一个标签页的 Agent 面板现场（只存界面状态，不存业务数据）。
class _PanelSnap {
  _PanelSnap({
    required this.steps,
    required this.result,
    required this.reasoning,
    required this.instruction,
    required this.error,
    required this.stopped,
    required this.subStreams,
    required this.subReasons,
    required this.contextParts,
    required this.contextUsed,
    required this.contextActual,
    required this.contextLimit,
  });

  final List<AgentEvent> steps;
  final String result;
  final String reasoning;
  final String instruction;
  final String? error;
  final String stopped;
  final Map<String, String> subStreams;
  final Map<String, String> subReasons;
  final List<Map<String, dynamic>> contextParts;
  final int contextUsed;
  final int contextActual;
  final int contextLimit;
}
