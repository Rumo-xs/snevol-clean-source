/// HTTP 适配器：把 Dart 引擎按**现有 wire 契约**暴露出去。
///
/// 为什么要有这一层（而不是直接用进程内调用）：
/// 1. 界面现在说的是 HTTP。有了它，后端从 Python 换成 Dart 时**前端一行都不用改**，
///    可以两个后端各跑一半时间做 A/B；
/// 2. 仓库里那 100 条压测说的是 HTTP。它们是目前唯一可执行的接口契约 ——
///    丢掉它，这次重写就只剩「看起来对」。
///
/// 但它**只是脚手架**：目标形态是引擎跑在界面的 isolate 里、进程内直调。
/// 所以这一层的实现刻意薄：手工路由、不引框架、不做中间件，
/// 等界面切过去之后，它可以整体删掉或只在开发/测试时启动。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'absorb.dart';
import 'book_assets.dart';
import 'brain.dart';
import 'builtin.dart';
import 'agent.dart';
import 'context.dart';
import 'credits.dart';
import 'decision_ledger.dart';
import 'epub.dart';
import 'agent_jobs.dart';
import 'ids.dart';
import 'import_book.dart';
import 'jethub.dart';
import 'jethub_channels.dart';
import 'gateway_probe.dart';
import 'jethub_host.dart';
import 'jethub_login.dart';
import 'global_knowledge.dart';
import 'knowledge.dart';
import 'llm.dart';
import 'revs.dart';
import 'models.dart';
import 'paths.dart';
import 'prompt_store.dart';
import 'write_batch.dart';
import 'write_pack.dart';
import 'write_pipeline.dart';
import 'write_plan.dart';
import 'write_router.dart';
import 'image_gen.dart';
import 'prefs_ledger.dart';
import 'runtime.dart';
import 'skills.dart';
import 'task_runner.dart';
import 'task_tree.dart';
import 'store.dart';
import 'store_api.dart';
import 'textio.dart' as textio;
import 'tools.dart';
import 'tts.dart';
import 'tts_api.dart';
import 'zip.dart';

part 'local_bridge.dart';
part 'routes_extra.dart';


/// 一次请求失败。status 直接对应 HTTP 状态码，detail 会原样进 `{"detail": ...}`。
///
/// detail 允许是 List：FastAPI/pydantic 的字段校验失败返回的是
/// `{"detail":[{type,loc,msg,...}]}`，前端与压测都按这个形状判。
class ApiError implements Exception {
  ApiError(this.status, this.detail);

  final int status;
  final Object detail;

  @override
  String toString() => 'ApiError($status): $detail';
}

/// 请求体上限。业务上限是 8MB（store 层判），这里留一倍余量挡住荒谬的请求，
/// 免得有人发 500MB 把进程内存打爆。
const int maxBodyBytes = 32 * 1024 * 1024;

/// 声明文件里这一条模型的原始字段（label / price / quality 这些引擎自己不用、
/// 界面要用的东西）。
Map<String, Object?> _rawModel(ProviderSpec p, int i) {
  final models = p.raw['models'];
  if (models is! List || i >= models.length) return const {};
  final m = models[i];
  return m is Map ? m.map((k, v) => MapEntry('$k', v)) : const {};
}

/// 只露尾巴四位：设置页要能认出是哪把钥匙，但不该把整串显示出来。
String _maskKey(String? key) {
  if (key == null || key.isEmpty) return '';
  if (key.length <= 6) return '…';
  return '…${key.substring(key.length - 4)}';
}

/// 启动器（`engine_launcher._complete`）复用一个引擎前会验这几条路由存在，
/// 少一条就当成"旧引擎"，宁可重启也不连一个缺接口的进程。
const List<String> _requiredPaths = <String>[
  '/v1/prefs',
  '/v1/projects/{pid}/chat',
  '/v1/projects/{pid}/prefs',
  '/v1/projects/{pid}/prefs/{id}/retire',
  '/v1/projects/{pid}/decisions',
  '/v1/projects',
  '/v1/projects/{pid}/chapters/{cid}',
  '/v1/agent/run',
];

class EngineServer {
  EngineServer({
    required this.token,
    StoreApi? store,
    Registry? registry,
    UsageLog? usage,
    bool autoStartJethub = true,
    this.address = '127.0.0.1',
    this.port = 0,
  })  : store = store ?? ProjectStore.instance,
        _autoStartJethub = autoStartJethub,
        usage = usage ?? UsageLog(joinPath([Paths.data, 'usage.jsonl'])),
        registry = registry ??
            (Registry(
              dirs: [...Paths.userProviderDirs.reversed],
              keyDir: Paths.keyDir,
              env: Platform.environment,
            )..reload()) {
    llm = LlmClient(registry: this.registry, usage: this.usage, credits: ledger);
    if (_autoStartJethub) {
      // 后台拉起宿主：它要 5–10 秒，不能挡引擎启动；起不来也只是少一块功能
      unawaited(JetHubHost.ensure().then((ok) async {
        if (ok) await JetHubHost.syncKey(this.registry);
      }));
    }
    // 通道自检：两个网关（8399 SEA / 8471+8472 node）是否比 wasm 旧。
    // 只读、不打用户服务；结果进日志，出 ENOENT 时一眼能看出该重启谁。
    unawaited(GatewayProbe().diagnose().then((d) {
      stdout.writeln(d.split('\n').map((l) => '[gw] $l').join('\n'));
    }));
    jobStore = AgentJobStore(this.store.root);
    // 上一进程留下的 running 不可能还活着 —— 显式标成 interrupted。
    // 用户重启界面后能看到「上一轮断在这里」，而不是一个永远转的假任务。
    final recovered = jobStore.recover();
    if (recovered > 0) {
      stdout.writeln('[job] recover：把 $recovered 个遗留任务标成 interrupted');
    }
    agent = Agent(
      store: this.store,
      llm: llm,
      tools: Tools(this.store, tts: tts, images: imageGen),
      // 换通道重试要挑候选 —— 不给它 registry，跨通道就退化成「候选池第一个」。
      registry: this.registry,
    );
    // 提示词外置之后，缺文件就是硬故障。启动时先喊一声，
    // 免得用户点下去才看到「缺少提示词 sys.agent」。
    // 让引擎自己说清它读了哪些目录 —— 「密钥明明配了却用不了」这类问题，
    // 九成是读到了另一套运行态（LOCALAPPDATA vs 仓库 .runtime）。
    final withKey = [
      for (final p in this.registry.all)
        if (this.registry.keyFor(p.id) != null) p.id
    ];
    stdout.writeln('[engine] home=${Paths.home}');
    stdout.writeln('[engine] keyDir=${Paths.keyDir}');
    stdout.writeln('[engine] providerDirs=${Paths.userProviderDirs}');
    stdout.writeln('[engine] 有密钥的厂商=${withKey.isEmpty ? '(一个都没有)' : withKey.join('/')}');
    final agentPick = this.registry.candidates(caps: const ['chat', 'tools']);
    stdout.writeln('[engine] agent 可用候选=${agentPick.length} 个'
        '${agentPick.isEmpty ? '' : '，首选 ${agentPick.first.$1.id}/${agentPick.first.$2.id}'}');

    final miss = PromptStore.instance.missing();
    if (miss.isNotEmpty) {
      stderr.writeln('[prompts] 缺少 ${miss.length} 个提示词：${miss.join(', ')}'
          '（目录 ${Paths.dartPromptsDir}）');
    }
  }

  final String token;
  final StoreApi store;
  final Registry registry;
  final UsageLog usage;
  late final LlmClient llm;
  late final Agent agent;

  /// 有声小说合成。与写作共用同一个书目录与厂商注册表 ——
  /// 音色配置、密钥、音频文件都在书里，不另开一套。
  late final TtsService tts = TtsService(store: store, registry: registry);

  /// 正文插图。与语音同样共用 registry —— 一把方舟 key 既写正文又出图。
  late final ImageGenService imageGen =
      ImageGenService(store: store, registry: registry);

  /// 封面与插图库。都属于"书目录里的静态资源"，与 TTS 的音频分开管。
  late final BookAssets assets = BookAssets(store);

  /// 自动写作任务队列。**并发 1** 是有意的：同一本书的世界状态必须串行推进，
  /// 两个任务同时写同一章会互相覆盖（世界状态带版本号也救不回来）。
  final JobQueue jobs = JobQueue(concurrency: 1);

  /// 进程级任务台账：**运行中的那一轮在这里，不在前端内存里**。
  /// 启动时把上一进程遗留的 running 判成 interrupted。
  late final AgentJobStore jobStore;

  /// 任务事件环（进程内，最近 200 条）。任务本身落盘，事件只是给界面看「正在干嘛」。
  final Map<String, List<Map<String, Object?>>> taskEvents = {};

  /// 积分账本：读余额走 JetHub 的 credits.balances，落盘在 data/ 下。
  late final CreditLedger ledger = CreditLedger(
    readBalances: (channel) async {
      final v = await _jethub.client.call('credits.balances', {'provider': channel});
      final arr = (v is Map ? v['accounts'] : null);
      if (arr is! List) return const <Map<String, Object?>>[];
      return [
        for (final a in arr)
          if (a is Map) balanceRow(a),
      ];
    },
  );
  final String address;
  final int port;
  final bool _autoStartJethub;

  HttpServer? _server;

  int get boundPort => _server?.port ?? port;

  Future<void> start() async {
    final server = await HttpServer.bind(
      address == '0.0.0.0' ? InternetAddress.anyIPv4 : InternetAddress.loopbackIPv4,
      port,
      shared: false,
    );
    _server = server;
    server.listen(_handle, onError: (Object _) {}, cancelOnError: false);
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  /// 进程内调用入口：把内存里的假请求交给同一套路由处理。
  /// HTTP 与本地调用因此共享全部业务判断，不会出现"两条路径语义不同步"。
  Future<Object?> routeForLocal(HttpRequest req) => _route(req);

  /// SSE 已经自己把响应写完了，_handle 看到这个标记就不再补一个 JSON。
  static final Object _sseHandled = Object();

  /// 旧「整条写作流水线」的开关。**默认关**。
  ///
  /// 那条路的毛病是把判断也接管了：模型只负责写字，该判断的地方没判断，
  /// 还把用户整句话当查询词去搜知识库。现在的做法是
  /// 「同一个 agent + 预装材料 + 收窄工具」，见 `write_pack.dart`。
  /// 这个开关只用于对比与回退。
  bool _legacyPipelineEnabled() {
    final v = Platform.environment['SNEVOL_WRITE_PIPELINE'];
    if (v == null || v.isEmpty) return false;
    return v == '1' || v.toLowerCase() == 'true' || v == 'on';
  }

  /// `/v1/agent/run`：真跑一轮 Agent，事件按 SSE 推给客户端。
  ///
  /// 事件名与 Python 版一致（thinking/delta/tool_call/tool_result/final/error/stopped），
  /// 所以界面不用改；客户端断开（点停止 / 关窗）会通过取消令牌掐断上游流。
  Future<void> _agentRun(HttpRequest req) async {
    final body = await _json(req);
    final pid = _requireString(body, 'project_id');
    final instruction = _requireString(body, 'instruction');
    final model = _requireString(body, 'model');
    final chapterId = _requireString(body, 'chapter_id');
    final budget = (body['token_budget'] as num?)?.toInt() ?? 0;
    // 思考强度挡位：界面传 low/medium/high，空 = 用厂商默认
    if (body.containsKey('reasoning_effort')) {
      llm.requestEffort = '${body['reasoning_effort'] ?? ''}'.trim();
    }
    // 界面把窗口宽高一起带上：模型要知道画布多宽才能排出看得清的图
    final viewport = (body['viewport'] as Map?)
        ?.map<String, Object?>((k, v) => MapEntry('$k', v));
    // 不复用旧任务：续跑由用户发话、模型自己去 list_agent_runs 找，
    // 引擎这边不再"猜"该接哪一条。

    final token = CancelToken();
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    res.headers.set('cache-control', 'no-cache');
    var closed = false;
    unawaited(res.done.then((_) {
      closed = true;
      token.cancel('客户端断开');
    }));
    // ---- 写作/改稿：一次调用走完，不进工具循环 ----
    //
    // 实测老路：写一章 22 步、改开头 69 步，其中七八成步数是模型在
    // 自己读知识库（9 次）/ 写计划（5 次）/ 翻旧章（2 次）。
    // 那些数据程序本来就有，不该让它一步步去取。
    //
    // 判不准一律落回老 agent：老路最多是慢，判错会写坏正文。
    // **先让模型理解这句话要做什么**，再决定走流水线还是老 agent。
    //
    // 以前这里是正则判意图，一句话里有错别字就崩（「损色」判不出「润色」，
    // 又被「描写」里的「写」带走，结果往正文后头追加了 4000 字）。
    // 现在是「先理解，再执行」：多花 2 秒做一次极轻的判断，
    // 换来的是听得懂人话、也不会把改写当续写。
    // 注意执行层仍然是**同一个 agent** —— 理解只决定「预装什么材料、给哪些工具」。
    final intentBook = store.get(pid);
    Stream<AgentEvent>? batchEvents;
    var intent = const WriteIntent('chat', why: '项目不存在');
    var planSummary = '';
    // 理解层**总是跑**：它是「听得懂人话」的前提，跟走哪条执行路无关。
    if (intentBook != null) {
      final plan = await planWrite(
        llm: llm,
        book: intentBook,
        instruction: instruction,
        chapterId: chapterId,
        modelRef: model,
        cancel: token,
      );
      intent = plan.toIntent();
      planSummary = plan.summary;
      stdout.writeln('[plan] ${plan.action} · $planSummary');
    }
    final writing = intent.isWrite || intent.isEdit;
    if (intent.kind != 'chat') {
      stdout.writeln('[route] ${intent.kind} · ${intent.why}');
    }

    // ---- 批量写章：**在 agent 之前分流** ----
    //
    // 「写1-5章」这类指令一旦落进 agent 工具循环，实测 147 步 /
    // 806 万输入 token（2026-11-20）。每章做的事只是"读前文 + 写正文"，
    // 而这两件事写作流水线本来就会做，不需要模型用工具一步步搬。
    //
    // 两道判据，都只认字面、零成本：
    //   1. 意图层明确给了多个章号（write_batch）—— 主路径
    //   2. 意图层判成 chat 但字面是明确的「写1-5章」—— 兜底
    //      （模型偶尔会漏判；漏一次的代价是 400 万 token，兜底值得）
    var batchNumbers = intent.wantedNumbers;
    // 兜底不能只看 `!writing`：模型也可能把「写1-5章」判成单章的
    // `new_chapter` / `continue_chapter`，那时 writing=true 却只写一章 ——
    // 用户以为五章都写了，实际落了一章。**只要字面是明确的多章范围就批量**，
    // 唯一例外是 edit（「改第1-3章」不是批量写）。
    if (batchNumbers.length < 2 && !intent.isEdit && intentBook != null) {
      final range = batchWriteRange(instruction);
      if (range != null) {
        batchNumbers = [
          for (var n = range.from; n <= range.to; n++) n
        ];
        stdout.writeln('[route] batch fallback · 字面章范围 ${range.from}-${range.to}'
            '（意图层判成 ${intent.kind}）');
      }
    }
    if (batchNumbers.length > 1 && intentBook != null) {
      final perChars =
          intent.targetChars > 0 ? intent.targetChars : 3000;
      // mode 来自 agent 的理解（planWrite）；兜底再按用户原话判一次，
      // 免得模型漏填 mode 时把「重新写」做成「跳过」（用户原话："不要偷懒"）。
      var batchMode = intent.mode;
      if (batchMode != 'rewrite' &&
          RegExp(r'重新写|重写|重来|再写一遍|重新来').hasMatch(instruction)) {
        batchMode = 'rewrite';
        stdout.writeln('[route] batch mode → rewrite（用户原话明确要求重写）');
      }
      final batchGoal = intent.goal.isNotEmpty ? intent.goal : instruction;
      batchEvents = WriteBatch(store: store, llm: llm, tools: agent.tools).run(
        bookId: pid,
        instruction: instruction,
        numbers: batchNumbers,
        targetChars: perChars,
        mode: batchMode,
        goal: batchGoal,
        planSummary: planSummary,
        modelRef: model,
        cancel: token,
      );
    }

    WriteScaffold? scaffold;
    if (writing && intentBook != null && !_legacyPipelineEnabled()) {
      // 材料先备好：它就不用为「已知的东西」来回跑二十几轮
      scaffold = buildWriteScaffold(
        store: store,
        tools: agent.tools,
        book: intentBook,
        instruction: instruction,
        chapterId: intent.chapters.isNotEmpty
            ? intent.chapters.first
            : (chapterId.isNotEmpty ? chapterId : ''),
        scope: intent.isEdit ? (intent.where.isEmpty ? 'all' : intent.where) : '',
      );
      stdout.writeln('[preload] ${scaffold.digest}');
    }

    // **注意这里的符号必须是 `!`**：
    // 上面装包用的是 `!_legacyPipelineEnabled()`（默认走新流水线），
    // 这里若写成 `_legacyPipelineEnabled()` 就会出现「装了新包、却跑老 agent」——
    // 实测 5 章跑了 147 步 / 806 万 token（2026-11-20），就是这一个字符。
    final Stream<AgentEvent> events = batchEvents ??
        ((writing && !_legacyPipelineEnabled())
            ? WritePipeline(store: store, llm: llm, tools: agent.tools).run(
                bookId: pid,
                instruction: instruction,
                intent: intent,
                planSummary: planSummary,
                modelRef: model,
                chapterId: chapterId,
                cancel: token,
              )
            : agent.run(
                bookId: pid,
                instruction: instruction,
                modelRef: model,
                chapterId: chapterId,
                tokenBudget: budget,
                cancel: token,
                viewport: viewport,
                preload: scaffold?.pack,
                // 对话/结构类任务给**导演面**（全量减专项），
                // 写作类任务给写作面。两边都不再无条件给 42 个工具。
                toolNames: scaffold == null
                    ? agent.tools.surfaceFor(instruction)
                    : writeRunTools(store, pid),
              ));

    // **任务台账**：这里包一层，把每一轮的开始/步骤/结果实时写盘。
    // 界面切走、SSE 断开、甚至整个进程重启，都能从盘上把现场接回来 ——
    // 不再只靠 Flutter 内存 `_panelSnaps`（那是"切界面就没了"的根因）。
    final job = jobStore.start(pid, instruction,
        model: model, chapterId: chapterId);
    stdout.writeln('[job] start ${job.id} pid=$pid');
    var jobDone = false;

    try {
      await for (final ev in events) {
        if (closed) break;
        res.add(utf8.encode('data: ${jsonEncode(ev.toJson())}\n\n'));
        await res.flush();

        // 每步都写：这是"锚定到进程"的那份真相。
        // 正文分片（sub_delta）不进台账 —— 一章几万字会把 JSON 撑爆，
        // 正文已经落库在 chapters/ 里，台账只记过程骨架。
        if (ev.type != 'sub_delta' && ev.type != 'sub_reasoning') {
          jobStore.step(job, ev.toJson());
        }
        if (ev.type == 'final' || ev.type == 'error' || ev.type == 'stopped') {
          job.status = switch (ev.type) {
            'final' => 'done',
            'error' => 'error',
            _ => 'stopped',
          };
          // 三条路径的 final 字段不统一：agent / write_pipeline 用 `content`，
          // 只有 write_batch 曾经用 `text`。**两个都读**，少一个就丢结论。
          job.result = '${ev.payload['content'] ?? ev.payload['text'] ?? ''}';
          job.error = '${ev.payload['message'] ?? ''}';
          job.stop = '${ev.payload['reason'] ?? ev.payload['stopped'] ?? ''}';
          if (ev.payload['usage'] is Map) {
            final u = ev.payload['usage'] as Map;
            // 同样两种键名：agent 的 final 用 input_tokens/output_tokens，
            // usage.jsonl 与探针常用 in/out。
            job.inputTokens = ((u['input_tokens'] ?? u['in']) as num?)?.toInt() ?? 0;
            job.outputTokens = ((u['output_tokens'] ?? u['out']) as num?)?.toInt() ?? 0;
          }
          jobStore.save(job);
          jobDone = true;
        }
      }
    } on JobCancelled {
      // 用户取消：正常收尾
      job.status = 'stopped';
      job.stop = '用户停止';
      jobStore.save(job);
      jobDone = true;
    } on IOException catch (e, st) {
      // 连接断了
      job.status = 'interrupted';
      job.stop = 'IO 异常：$e';
      jobStore.save(job);
      jobDone = true;
      stderr.writeln('[job] ${job.id} IO 异常：$e\n'
          '${st.toString().split('\n').take(30).join('\n')}');
    } catch (e, st) {
      // **异常必须同时进 SSE 和台账**。
      // 以前只发 SSE：前端断线/切走之后就只剩「引擎异常结束」五个字，
      // 用户看到的是"莫名停止"，连我自己也查不到原因（2026-11-22）。
      final msg = '$e';
      job.status = 'error';
      job.error = msg;
      job.stop = '运行中抛异常：${msg.length > 180 ? '${msg.substring(0, 180)}…' : msg}';
      jobStore.save(job);
      jobDone = true;
      // 前 6 行栈写进日志，够定位到具体位置
      final head = st.toString().split('\n').take(6).join('\n');
      stderr.writeln('[job] ${job.id} 异常：$msg\n$head');
      if (!closed) {
        res.add(utf8.encode(
            'data: ${jsonEncode({'type': 'error', 'message': msg})}\n\n'));
      }
    } finally {
      // 客户端断开 / 抛异常 / 引擎退出，都可能让这一轮没有终态。
      // **必须补一条**，否则台账里永远 running，前端查回来还以为在跑。
      if (!jobDone && job.status == 'running') {
        job.status = 'interrupted';
        job.stop = closed ? '客户端断开（可能切了界面）' : '引擎异常结束';
        jobStore.save(job);
      }
      stdout.writeln('[job] ${job.status} ${job.id} steps=${job.steps.length}');
      try {
        await res.close();
      } on IOException {
        // 已断开
      }
    }
  }

  /// `/v1/llm/stream`：单轮流式补全（不走 Agent 循环）。
  ///
  /// 契约照 Python 版：给了 `project_id` 就由引擎**分层装配上下文**
  /// （前提 / 最近章节 / 角色卡 / 上一章结尾），messages 里只留用户指令。
  /// 不装配的话模型会回"你没把上一章发给我"——手机端第一次跑就是这样。
  Future<void> _llmStream(HttpRequest req) async {
    final body = await _json(req);
    final pid = _requireString(body, 'project_id');
    final taskRaw = _requireString(body, 'task');
    final task = taskRaw.isEmpty ? 'write' : taskRaw;
    final cid = _requireString(body, 'chapter_id');
    final selection = _requireString(body, 'selection');
    final model = _requireString(body, 'model');
    final system = _requireString(body, 'system');
    var messages = <Map<String, Object?>>[
      for (final m in (body['messages'] as List?) ?? const [])
        if (m is Map) m.map((k, v) => MapEntry('$k', v)),
    ];
    final token = CancelToken();

    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    res.headers.set('cache-control', 'no-cache');
    var closed = false;
    unawaited(res.done.then((_) {
      closed = true;
      token.cancel('客户端断开');
    }));
    void frame(Map<String, Object?> payload) {
      if (closed) return;
      // 字段名必须和 Python 的 StreamEvent 一致（`text`，不是 `content`）：
      // 界面侧 LlmEvent 读的是 text，写错名字的后果是"帧全收到了、正文一个字没有"。
      res.add(utf8.encode('data: ${jsonEncode(payload)}\n\n'));
    }

    try {
      ContextPack? pack;
      if (pid.isNotEmpty) {
        final book = store.get(pid);
        if (book == null) {
          frame({'type': 'error', 'code': 'no_project', 'message': '项目不存在: $pid'});
          return;
        }
        final instruction =
            messages.isNotEmpty ? '${messages.last['content'] ?? ''}' : '';
        final others = book.ordered().where((c) => c.id != cid).toList();
        final tail = (cid.isEmpty || others.isEmpty)
            ? ''
            : store.readChapter(pid, others.last.id);
        final kb = KnowledgeBase(store);
        pack = assemble(
          book,
          task: task,
          instruction: instruction,
          chapterId: cid,
          chapterText: selection,
          previousTail:
              tail.length > 800 ? tail.substring(tail.length - 800) : tail,
          // 常驻：全文、不截断（这条路上它本来就是"整篇喂进去"的语义）
          alwaysText: [
            for (final d in kb.alwaysDocs(pid))
              '## ${d.title}（id=${d.id}）\n${kb.readText(pid, d.id)}',
          ].join('\n\n'),
        );
        messages = [
          {'role': 'user', 'content': pack.userText},
        ];
        // 先推一帧上下文构成：面板据此显示"这次喂了多少字、由什么组成"
        frame({
          'type': 'context',
          'total_chars': pack.chars,
          'blocks': pack.toJson(),
        });
      }

      final caps = switch (task) {
        'write' => const ['long_form'],
        'summarize' || 'analyze' || 'chat' => const ['chat'],
        _ => const <String>[],
      };
      final msgs = <Map<String, Object?>>[
        if ((pack?.system ?? system).isNotEmpty)
          {'role': 'system', 'content': pack?.system ?? system},
        ...messages,
      ];
      final maxTokens = (body['max_tokens'] as num?)?.toInt();
      final temperature = (body['temperature'] as num?)?.toDouble();

      await for (final delta in llm.stream(
        modelRef: model,
        messages: msgs,
        caps: caps.isEmpty ? const ['chat'] : caps,
        temperature: temperature ?? 0.7,
        maxTokens: maxTokens,
        purpose: task,
        bookId: pid,
        cancel: token,
      )) {
        if (closed) break;
        if (delta.reasoning.isNotEmpty) {
          frame({'type': 'reasoning', 'text': delta.reasoning});
        }
        if (delta.text.isNotEmpty) frame({'type': 'delta', 'text': delta.text});
        if (delta.reply != null) {
          frame({
            'type': 'done',
            'text': delta.reply!.content,
            'model': delta.reply!.model,
            'finish': delta.reply!.finish,
            'usage': delta.reply!.usage.toJson(),
          });
        }
        if (delta.error != null) {
          frame({
            'type': 'error',
            'message': delta.error!.message,
            'code': delta.error!.code,
          });
        }
        await res.flush();
      }
    } on JobCancelled {
      // 取消是正常路径
    } on IOException {
      // 断开
    } catch (e) {
      frame({'type': 'error', 'message': '$e'});
    } finally {
      try {
        await res.close();
      } on IOException {
        // 已断开
      }
    }
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final res = await _route(req);
      if (identical(res, _sseHandled)) return;
      await _send(req, 200, res);
    } on ApiError catch (e) {
      await _send(req, e.status, {'detail': e.detail});
    } on JethubError catch (e) {
      // 宿主没起（最常见）与业务拒绝要分开：前者等用户启动，后者是操作不对
      await _send(req, e.offline ? 503 : 400, {'detail': e.message, 'code': e.code});
    } on LlmError catch (e) {
      // 模型层失败要能区分「没配模型」和「上游挂了」：前者是用户该去设置页，
      // 后者是等一会儿再试。混成 500 的话界面只能说一句"引擎错误"。
      await _send(req, e.code == 'no_model' || e.code == 'no_key' ? 409 : 502,
          {'detail': e.message, 'code': e.code});
    } on ArgumentError catch (e) {
      // 业务校验一律用 ArgumentError：统一翻成 400，别让它变成 500
      await _send(req, 400, {'detail': '${e.message}'});
    } catch (e) {
      await _send(req, 500, {'detail': '引擎内部错误：$e'});
    }
  }

  Future<Object?> _route(HttpRequest req) async {
    final path = req.uri.path;
    final seg = path.split('/').where((s) => s.isNotEmpty).toList();

    // 健康检查不设门槛：宿主/启动器要靠它探活，那时候还没拿到 token。
    if (path == '/health' && req.method == 'GET') {
      return {'ok': true, 'version': engineVersion, 'providers': 0};
    }

    if (token.isNotEmpty && req.headers.value('x-snevol-token') != token) {
      throw ApiError(401, 'invalid token');
    }

    // SSE：客户端断开时这里会抛，交给 _handle 之前必须自己吞掉，
    // 否则每次「用户点停止」都在日志里留一条 500。
    if (path == '/v1/agent/run' && req.method == 'POST') {
      await _agentRun(req);
      return _sseHandled;
    }
    if (path == '/v1/llm/stream' && req.method == 'POST') {
      await _llmStream(req);
      return _sseHandled;
    }

    // ---- 启动与探测所需的最小端点（界面第一屏就会问这些）
    if (path == '/openapi.json' && req.method == 'GET') {
      return {
        'openapi': '3.0.0',
        'info': {'title': 'snevol engine (dart)', 'version': engineVersion},
        'paths': {
          for (final p in _requiredPaths) p: {'get': {'summary': 'dart'}},
        },
      };
    }

    // ---- 生图（正文插图） ----
    // 放在厂商 CRUD 之前：这一组是「一次性拿一张图」，与厂商配置无关，
    // 但同样要读 registry 的 key/base_url。
    if (path == '/v1/images/models' && req.method == 'GET') {
      return {'models': imageGen.models()};
    }
    if (path == '/v1/images/generate' && req.method == 'POST') {
      final body = await _json(req);
      final pid = _requireString(body, 'project_id').trim();
      if (pid.isEmpty) throw ApiError(400, '缺少 project_id');
      try {
        final shot = await imageGen.generate(
          projectId: pid,
          provider: '${body['provider'] ?? ''}',
          model: '${body['model'] ?? ''}',
          prompt: _requireString(body, 'prompt'),
          size: '${body['size'] ?? '2K'}',
          title: '${body['title'] ?? ''}',
          format: '${body['format'] ?? 'png'}',
          // 界面路径：模型必须用户亲选，绝不静默回落到第一个
          strictModel: true,
        );
        return {'ok': true, 'image': shot.toJson()};
      } on ImageGenError catch (e) {
        throw ApiError(e.status >= 400 && e.status < 600 ? e.status : 502, e.toJson());
      }
    }

    // ---- 厂商 CRUD ----
    // 之前 Dart 引擎只有「读」：桌面/手机点保存都是 404，界面看着能填但存不进去。
    // 这一组按 Python 契约补齐，手机端的"自定义厂商 + 自定义模型"才有落脚处。
    if (path == '/v1/providers/meta' && req.method == 'GET') {
      return {
        'protocols': [
          {'id': 'openai', 'label': 'OpenAI 兼容', 'hint': 'DeepSeek / Kimi / GLM / 硅基流动 / one-api'},
          {'id': 'anthropic', 'label': 'Anthropic Messages', 'hint': 'Claude 官方'},
          {'id': 'gemini', 'label': 'Google Gemini', 'hint': 'generateContent'},
          {'id': 'ark', 'label': '火山方舟', 'hint': '/api/v3 或 /api/plan/v3；文本走 chat、生图走 images/generations'},
          {'id': 'custom', 'label': '自定义（按 OpenAI 兼容处理）', 'hint': '自建网关'},
        ],
        'caps': [
          {'id': 'chat', 'label': '对话', 'hint': '基础可用'},
          {'id': 'long_form', 'label': '长文写作', 'hint': '没有它不会被派写字任务'},
          {'id': 'json', 'label': '结构化输出', 'hint': '出计划、角色卡'},
          {'id': 'tools', 'label': '工具调用', 'hint': '函数调用'},
          {'id': 'planning', 'label': '规划推理', 'hint': '卷纲与总策划'},
          {'id': 'reasoning', 'label': '思维链', 'hint': '会额外产出 reasoning 流'},
          {'id': 'image', 'label': '图片生成', 'hint': '正文插图的候选模型'},
          {'id': 'video', 'label': '视频生成', 'hint': '文/图生视频任务'},
          {'id': 'tts', 'label': '语音合成', 'hint': '把章节读成音频'},
          {'id': 'asr', 'label': '语音识别', 'hint': '转写与对齐'},
          {'id': 'embedding', 'label': '向量化', 'hint': '知识库召回'},
          {'id': 'three_d', 'label': '3D 生成', 'hint': '图生 3D 资产'},
          {'id': 'vision', 'label': '视觉理解', 'hint': '能读图/视频帧'},
        ],
        'auth_types': [
          {'id': 'bearer', 'label': 'Authorization: Bearer'},
          {'id': 'header', 'label': '自定义请求头（如 x-api-key）'},
          {'id': 'query', 'label': 'URL 参数'},
          {'id': 'none', 'label': '不需要密钥（本地部署）'},
        ],
        'user_dir': registry.userProvidersDir,
      };
    }

    final keyMatch = RegExp(r'^/v1/providers/([^/]+)/key$').firstMatch(path);
    if (keyMatch != null && req.method == 'PUT') {
      final id = Uri.decodeComponent(keyMatch.group(1)!);
      final body = await _json(req);
      final key = _requireString(body, 'key').trim();
      try {
        registry.saveKey(id, key);
      } on ArgumentError catch (e) {
        throw ApiError(404, '${e.message}');
      }
      return {
        'ok': true,
        'has_key': registry.keyFor(id) != null,
        'key_masked': _maskKey(registry.keyFor(id)),
      };
    }

    final provMatch = RegExp(r'^/v1/providers/([^/]+)$').firstMatch(path);
    if (provMatch != null) {
      final id = Uri.decodeComponent(provMatch.group(1)!);
      if (req.method == 'PUT') {
        final body = await _json(req);
        final specId = _requireString(body, 'id').trim();
        if (specId != id) throw ApiError(400, '路径 id 与 body.id 不一致');
        if (_requireString(body, 'base_url').trim().isEmpty) {
          throw ApiError(400, 'base_url 不能为空');
        }
        final models = (body['models'] as List?) ?? const [];
        final seen = <String>{};
        for (final m in models) {
          if (m is! Map) continue;
          final mid = '${m['id'] ?? ''}'.trim();
          if (mid.isEmpty) throw ApiError(400, '模型 id 不能为空');
          if (!seen.add(mid)) throw ApiError(400, '模型 id 重复：$mid');
        }
        try {
          registry.saveProvider(body.map((k, v) => MapEntry('$k', v)));
        } on ArgumentError catch (e) {
          throw ApiError(400, '${e.message}');
        }
        return {'ok': true, 'id': id, 'source': registry.sourceOf(id)};
      }
      if (req.method == 'DELETE') {
        if (registry.byId(id) == null) throw ApiError(404, '厂商不存在');
        if (registry.sourceOf(id) == 'builtin') {
          return {
            'ok': false,
            'removed': false,
            'message': '这是内置配置，不能删除。可以改成「禁用」，或直接编辑覆盖它。',
          };
        }
        final removed = registry.deleteProvider(id);
        return {
          'ok': removed,
          'removed': removed,
          'message': removed ? '已删除自定义配置' : '没有可删除的用户配置',
        };
      }
    }

    if (path == '/v1/providers' && req.method == 'GET') {
      // 形状必须和 Python 版逐字段一致：界面侧 ProviderInfo/ModelInfo 直接
      // 按 `models: [...]`（不是数量）、`auth.key_ref`、`price`、`quality` 解析。
      // 我最初按"够用就行"返回了 models 的**个数**，界面一启动就报
      // 「type 'int' is not a subtype of type 'List<dynamic>?'」——厂商页整个空白。
      return {
        'providers': [
          for (final p in registry.all)
            {
              ...p.raw,
              'id': p.id,
              'label': '${p.raw['label'] ?? ''}'.isEmpty ? p.id : p.raw['label'],
              'protocol': p.protocol,
              'base_url': p.baseUrl,
              'enabled': p.raw['enabled'] ?? true,
              'source': registry.sourceOf(p.id),
              'has_key': registry.keyFor(p.id) != null,
              'key_masked': _maskKey(registry.keyFor(p.id)),
              'auth': p.raw['auth'] ??
                  {'type': 'bearer', 'key_ref': p.keyRef},
              'notes': p.raw['notes'] ?? '',
              'quirks': p.quirks,
              'models': [
                for (var i = 0; i < p.models.length; i++)
                  {
                    ..._rawModel(p, i),
                    'id': p.models[i].id,
                    'api_id': p.models[i].apiId,
                    'caps': p.models[i].caps,
                    'ctx_in': p.models[i].ctxIn,
                    'ctx_out': p.models[i].ctxOut,
                  },
              ],
            },
        ],
        'errors': registry.errors,
      };
    }

    if (path == '/v1/providers/reload' && req.method == 'POST') {
      registry.reload();
      return {
        'ok': true,
        'count': registry.all.length,
        'errors': registry.errors,
      };
    }

    if (path == '/v1/prefs') {
      final f = File(joinPath([Paths.home, 'prefs.json']));
      if (req.method == 'GET') {
        final data = textio.readJson(f);
        final m = data is Map ? data : <String, Object?>{};
        // **两层都要给**：老的调用方读 `prefs`，前端读顶层 `agents` / `models`。
        // 只给 `prefs` 时前端拿不到 agents → 「正文写作模型」永远显示「跟随主模型」，
        // 而文件里其实配着另一个模型 —— 显示和实际不一致就是这么来的。
        return {'prefs': m, ...m};
      }
      if (req.method == 'PUT' || req.method == 'POST') {
        final body = await _json(req);
        _writePrefsFile(f, body);
        return {'ok': true};
      }
      throw ApiError(405, 'method not allowed');
    }

    // 子代理模型：`{"agent":"drafter","ref":"provider/model"}`，ref 为空 = 跟随主模型。
    //
    // **这条路由以前根本不存在**，前端一直在 PUT 一个 404 —— 用户点了「跟随主模型」，
    // 界面变了、文件没变，下次启动读回来的还是旧模型。这就是
    // 「程序真正用的模型和前端显示不一致」的根因。
    if (path == '/v1/prefs/agent') {
      if (req.method != 'PUT' && req.method != 'POST') {
        throw ApiError(405, 'method not allowed');
      }
      final body = await _json(req);
      final agent = '${body['agent'] ?? ''}'.trim();
      final ref = '${body['ref'] ?? ''}'.trim();
      if (agent.isEmpty) throw ApiError(400, 'agent 不能为空');
      final f = File(joinPath([Paths.home, 'prefs.json']));
      final prefs = _prefsMap(f);
      final agents = prefs['agents'] is Map
          ? Map<String, Object?>.from(
              (prefs['agents'] as Map).map((k, v) => MapEntry('$k', v)))
          : <String, Object?>{};
      if (ref.isEmpty) {
        agents.remove(agent); // 跟随主模型 = 真的把这个键删掉，不是写空串
      } else {
        agents[agent] = ref;
      }
      if (agents.isEmpty) {
        prefs.remove('agents');
      } else {
        prefs['agents'] = agents;
      }
      _writePrefsFile(f, prefs);
      return {'ok': true, 'agents': agents};
    }

    // 主模型偏好：`{"ref":"provider/model","ctx":"1m","effort":""}`
    if (path == '/v1/prefs/model') {
      if (req.method != 'PUT' && req.method != 'POST') {
        throw ApiError(405, 'method not allowed');
      }
      final body = await _json(req);
      final ref = '${body['ref'] ?? ''}'.trim();
      if (ref.isEmpty) throw ApiError(400, 'ref 不能为空');
      final f = File(joinPath([Paths.home, 'prefs.json']));
      final prefs = _prefsMap(f);
      final prev = prefs['model'] is Map
          ? Map<String, Object?>.from(
              (prefs['model'] as Map).map((k, v) => MapEntry('$k', v)))
          : <String, Object?>{};
      prev['ref'] = ref;
      if (body.containsKey('ctx')) prev['ctx'] = '${body['ctx'] ?? ''}';
      if (body.containsKey('effort')) prev['effort'] = '${body['effort'] ?? ''}';
      prefs['model'] = prev;
      _writePrefsFile(f, prefs);
      return {'ok': true, 'model': prev};
    }

    if (path == '/v1/usage' && req.method == 'GET') {
      final pid = req.uri.queryParameters['project_id'] ?? '';
      return {'ok': true, ...usage.summary(bookId: pid.isEmpty ? null : pid)};
    }

    // ---- 有声小说（TTS）----
    // 放在书/章路由之前：这一组自己认 `v1/projects/{pid}/tts/...`，
    // 混在 chapters 分支里会让两边都难读。
    final ttsRes = await tryTtsApi(req, seg, tts);
    if (ttsRes != null) return ttsRes;

    // /v1/projects[/{pid}[/chapters[/{cid}[...]]]]
    if (seg.length >= 2 && seg[0] == 'v1' && seg[1] == 'projects') {
      if (seg.length == 2) {
        switch (req.method) {
          case 'GET':
            return {
              'projects': [for (final p in store.listProjects()) _projectJson(p)],
            };
          case 'POST':
            final body = await _json(req);
            // pydantic 的规矩：`title: str` 是必填且不宽容 —— 缺字段或类型不对都 422，
            // 不能像读老数据那样把 123 当 "123"。前端与压测都按 422 判。
            final title = _requireString(body, 'title', required: true).trim();
            if (title.isEmpty) throw ApiError(400, '书名不能为空');
            final p = store.create(
              title,
              premise: _requireString(body, 'premise').trim(),
              genre: _requireString(body, 'genre').trim(),
            );
            return {'ok': true, 'project': p.toJson()};
        }
        throw ApiError(405, 'method not allowed');
      }

      final pid = Uri.decodeComponent(seg[2]);
      if (seg.length == 3) {
        switch (req.method) {
          case 'GET':
            return {'project': _projectJson(_require(pid))};
          case 'DELETE':
            // **不要先 _require(pid)**：导入中断会留下「目录在、book.json 没了」的
            // 空壳，store.get() 读不到 → 404「书不存在」，而这本幽灵却卡在
            // 书库里删不掉（用户看到的就是「点了没反应 / 报错」）。
            // 只要有目录就允许清走。
            final dir = Directory(joinPath([store.root, pid]));
            if (!dir.existsSync()) throw ApiError(404, '书不存在：$pid');
            // **移进回收站，不直接删**。一本书几十万字，误点一次就没了太狠；
            // 放进 <home>/trash/<书名>-<时间戳>，确认不要了再自己清。
            final trash = Directory(joinPath([Paths.home, 'trash']))
              ..createSync(recursive: true);
            final stamp = DateTime.now()
                .toIso8601String()
                .replaceAll(':', '')
                .replaceAll('.', '');
            final target = joinPath([trash.path, '$pid-$stamp']);
            dir.renameSync(target);
            return {'ok': true, 'moved_to': target};
        }
        throw ApiError(405, 'method not allowed');
      }

      if (seg[3] == 'builtin') {
        final kit = BuiltinKit(store);
        if (req.method == 'GET') {
          _require(pid);
          return {'ok': true, 'builtin': kit.stats(pid)};
        }
        if (req.method == 'POST') {
          // 老项目（固有知识库上线前建的）走这里补装，幂等
          _require(pid);
          // force：修复语义是「把缺的补回来」，已装但文件被删的包也要重装
          return {'ok': true, 'builtin': kit.ensure(pid, force: true)};
        }
        throw ApiError(405, 'method not allowed');
      }

      // 进程级任务台账：前端切界面/重启后从这里把「正在跑的那一轮」接回来。
      // 与 chat/turns.jsonl 的分工：那里是**结果**，这里是**当前状态与过程**。
      if (seg[3] == 'jobs') {
        _require(pid);
        if (seg.length == 4 && req.method == 'GET') {
          final active = jobStore.active(pid);
          return {
            'active': active?.activeView,
            'jobs': [for (final j in jobStore.list(pid)) j.toJson()],
          };
        }
        // `active` 必须在通用 `load(id)` 之前判 —— 否则会被当成 job id
        // 查一遍再报 404，前端永远拿不到活跃任务（2026-11-20 复查发现）。
        if (seg.length == 5 && seg[4] == 'active' && req.method == 'GET') {
          return {'active': jobStore.active(pid)?.activeView};
        }
        if (seg.length == 5 && req.method == 'GET') {
          final j = jobStore.load(pid, Uri.decodeComponent(seg[4]));
          if (j == null) throw ApiError(404, '没有这个任务：$pid/${seg[4]}');
          return {'job': j.toJson()};
        }
        throw ApiError(405, 'method not allowed');
      }

      if (seg[3] == 'chat') {
        final chat = ChatStore(store);
        if (seg.length == 4) {
          if (req.method == 'GET') {
            _require(pid);
            return {'turns': chat.load(pid)};
          }
          if (req.method == 'DELETE') {
            _require(pid);
            chat.clear(pid);
            return {'ok': true, 'cleared': true};
          }
        }
        if (seg.length == 5) {
          if (req.method == 'DELETE') {
            _require(pid);
            final tid = Uri.decodeComponent(seg[4]);
            // 找不到就说找不到。静默成功会让界面把自己那行删了、重开又冒出来。
            if (!chat.deleteTurn(pid, tid)) {
              throw ApiError(404, '没有这一轮会话：$tid');
            }
            return {'ok': true, 'deleted': tid};
          }
        }
        throw ApiError(405, 'method not allowed');
      }

      if (seg[3] == 'transform' && req.method == 'POST') {
        _require(pid);
        final body = await _json(req);
        final op = _requireString(body, 'op', required: true);
        (String, int) Function(String) fn;
        switch (op) {
          case 'indent':
            fn = _indent;
          case 'replace':
            final find = _requireString(body, 'find');
            if (find.isEmpty) throw ApiError(400, '查找内容为空');
            final repl = _requireString(body, 'replace');
            fn = (t) => (t.replaceAll(find, repl), find.allMatches(t).length);
          default:
            throw ApiError(400, '未知操作：$op');
        }
        // 单章 or 整本
        final cid = _requireString(body, 'chapter_id');
        if (cid.isNotEmpty) {
          final (newText, changed) = fn(store.readChapter(pid, cid));
          if (changed > 0) store.writeChapter(pid, cid, newText);
          return {'ok': true, 'hits': changed, 'chapters': changed > 0 ? 1 : 0};
        }
        return {'ok': true, ...store.transformChapters(pid, fn)};
      }

      // ---- 封面 ----
      if (seg[3] == 'cover') {
        _require(pid);
        if (req.method == 'GET') {
          return {'cover': assets.coverPath(pid)};
        }
        if (req.method == 'PUT' || req.method == 'POST') {
          final body = await _json(req);
          final path = _requireString(body, 'path').trim();
          if (path.isEmpty) throw ApiError(400, '缺少图片路径');
          final saved = assets.setCover(pid, path);
          return {'ok': true, 'cover': saved};
        }
        if (req.method == 'DELETE') {
          return {'ok': assets.removeCover(pid)};
        }
        throw ApiError(405, 'method not allowed');
      }

      // ---- 图片库 ----
      if (seg[3] == 'images') {
        _require(pid);
        if (seg.length == 4) {
          if (req.method == 'GET') {
            return {
              'images': [
                for (final m in assets.images(pid)) m
              ],
            };
          }
          if (req.method == 'POST') {
            final body = await _json(req);
            final path = _requireString(body, 'path').trim();
            if (path.isEmpty) throw ApiError(400, '缺少图片路径');
            final tags = [
              for (final t in ((body['tags'] as List?) ?? const [])) '$t'
            ];
            final row = assets.addImage(
              pid,
              path,
              title: '${body['title'] ?? ''}',
              tags: tags,
            );
            return {'ok': true, 'image': row};
          }
          throw ApiError(405, 'method not allowed');
        }
        final iid = Uri.decodeComponent(seg[4]);
        if (seg.length == 5) {
          if (req.method == 'DELETE') {
            if (!assets.removeImage(pid, iid)) throw ApiError(404, '没有这张图');
            return {'ok': true};
          }
          if (req.method == 'PUT') {
            final body = await _json(req);
            final tags = body['tags'] == null
                ? null
                : [for (final t in (body['tags'] as List? ?? const [])) '$t'];
            final ok = assets.renameImage(
              pid,
              iid,
              title: body['title'] == null ? null : '${body['title']}',
              tags: tags,
            );
            if (!ok) throw ApiError(404, '没有这张图');
            return {'ok': true};
          }
        }
        if (seg.length == 6 && seg[5] == 'cover' && req.method == 'POST') {
          final cover = assets.setCoverFromImage(pid, iid);
          return {'ok': true, 'cover': cover};
        }
        throw ApiError(405, 'method not allowed');
      }

      if (seg[3] == 'chapters') {
        if (seg.length == 4) {
          if (req.method != 'POST') throw ApiError(405, 'method not allowed');
          _require(pid);
          final body = await _json(req);
          final ch = store.addChapter(pid, _requireString(body, 'title').trim());
          return {'ok': true, 'chapter': ch.toJson()};
        }

        final cid = Uri.decodeComponent(seg[4]);
        if (seg.length == 5) {
          switch (req.method) {
            case 'GET':
              _require(pid);
              _validChapterId(cid);
              return {'chapter_id': cid, 'content': store.readChapter(pid, cid)};
            case 'PUT':
              _require(pid);
              final body = await _json(req);
              final content = _requireString(body, 'content');
              final ch = store.writeChapter(pid, cid, content);
              // 保存之后**后台**回落：摘要 / 事实 / 角色状态。
              // 不 await —— 保存不该等模型；同一章连按保存会被 key 去重取代。
              if (content.trim().length >= Absorber.minChars) {
                jobs.enqueue('absorb:$pid:$cid', 'absorb', (token) async {
                  await Absorber(store: store, llm: llm).absorb(pid, cid);
                }, priority: JobPriority.background, replace: true);
              }
              return {'ok': true, 'chapter': ch.toJson()};
            case 'DELETE':
              _require(pid);
              if (!store.deleteChapter(pid, cid)) throw ApiError(404, '章节不存在');
              return {'ok': true};
          }
          throw ApiError(405, 'method not allowed');
        }

        if (seg.length == 6 && seg[5] == 'snapshots' && req.method == 'GET') {
          _require(pid);
          return {'snapshots': store.listSnapshots(pid, cid)};
        }

        if (seg.length == 6 && seg[5] == 'restore' && req.method == 'POST') {
          _require(pid);
          _validChapterId(cid);
          final body = await _json(req);
          final stamp = _requireString(body, 'stamp', required: true);
          if (!store.restore(pid, cid, stamp)) {
            throw ApiError(404, '快照不存在：$stamp');
          }
          return {'ok': true};
        }
      }
    }

    // 项目域的其余端点：能做的真做，做不了的给 501（绝不给 404）
    final extra = await tryExtra(req, seg);
    if (extra != null) return extra;

    throw ApiError(404, 'not found');
  }

  /// 项目 json + 封面路径。封面不进 book.json：它由目录里的 cover.* 决定，
  /// 用户手工丢一张图进去也算数。
  Map<String, Object?> _projectJson(Project p) => {
        ...p.toJson(),
        'cover': assets.coverPath(p.id),
      };

  Project _require(String pid) {
    final p = store.get(pid);
    if (p == null) throw ApiError(404, '项目不存在');
    return p;
  }

  void _validChapterId(String cid) {
    if (!RegExp(r'^ch\d{3,}$').hasMatch(cid)) {
      throw ApiError(400, '非法的章节 id: $cid');
    }
  }

  Future<Map<String, Object?>> _json(HttpRequest req) async {
    final bytes = <int>[];
    await for (final chunk in req) {
      bytes.addAll(chunk);
      if (bytes.length > maxBodyBytes) throw ApiError(413, '请求体过大');
    }
    if (bytes.isEmpty) return const <String, Object?>{};
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) throw ApiError(400, '请求体必须是 JSON 对象');
      return decoded.map((k, v) => MapEntry('$k', v));
    } on FormatException {
      throw ApiError(400, '请求体不是合法 JSON');
    }
  }

  Future<void> _send(HttpRequest req, int status, Object? body) async {
    final res = req.response;
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    // 中文必须原样输出：ensure_ascii 那种 \uXXXX 会让 diff 与 grep 都难受
    res.add(utf8.encode(jsonEncode(body)));
    await res.close();
  }
}

/// 给每行加首行缩进（全角两格）。已经缩进过的、空行都跳过 —— 与 Python 一致。
(String, int) _indent(String text) {
  final lines = <String>[];
  var n = 0;
  for (final line in text.split('\n')) {
    if (line.trim().isEmpty || line.startsWith('\u3000\u3000')) {
      lines.add(line);
      continue;
    }
    lines.add('\u3000\u3000$line');
    n++;
  }
  return (lines.join('\n'), n);
}

/// 取一个字符串字段，行为对齐 pydantic：
/// - 缺字段且 [required] → 422
/// - 有值但不是字符串 → 422（pydantic v2 不会把 123 转成 "123"）
/// - 缺字段且可选 → 空串
String _requireString(Map<String, Object?> body, String key, {bool required = false}) {
  final v = body[key];
  if (v == null) {
    if (required) {
      throw ApiError(422, [
        {
          'type': 'missing',
          'loc': ['body', key],
          'msg': 'Field required',
        }
      ]);
    }
    return '';
  }
  if (v is! String) {
    throw ApiError(422, [
      {
        'type': 'string_type',
        'loc': ['body', key],
        'msg': 'Input should be a valid string',
      }
    ]);
  }
  return v;
}


/// 读 prefs.json。文件不存在或坏了都退回空 map ——
/// 读不到一个偏好不该让整个引擎起不来。
Map<String, Object?> _prefsMap(File f) {
  final d = textio.readJson(f);
  if (d is! Map) return <String, Object?>{};
  return Map<String, Object?>.from(d.map((k, v) => MapEntry('$k', v)));
}

/// 原子写 prefs.json（临时文件 + rename）。
///
/// 直接覆盖写在断电/崩溃时会留下半截 JSON，下次启动就读不到任何偏好 ——
/// 表现是「设置全丢了」，查起来很费劲。
void _writePrefsFile(File f, Object? body) {
  f.parent.createSync(recursive: true);
  final text = const JsonEncoder.withIndent('  ').convert(body);
  final tmp = File('${f.path}.tmp')..writeAsStringSync(text, flush: true);
  try {
    tmp.renameSync(f.path);
  } on FileSystemException {
    f.writeAsStringSync(text, flush: true);
  }
}
