/// LLM 接入层：厂商声明 → 请求 → SSE 解析 → 用量记账。
///
/// 重构期只做**一条协议**：OpenAI 兼容（`/chat/completions`）。
/// 这不是偷懒 —— 九家里有七家（jethub 网关 / deepseek / moonshot / zhipu /
/// siliconflow / openrouter / openai）都是这个形状，先把这条打穿，
/// Anthropic 与 Gemini 的差异（system 独立字段、SSE 事件型协议）留到后面单独加。
/// 遇到不认识的协议会明确报错，而不是猜着发请求。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'credits.dart';
import 'paths.dart';
import 'runtime.dart';
import 'stream_diag.dart';

/// opencode 网关要求每个请求带会话头，缺了直接 400：
/// `Request is missing x-opencode-session and cannot be routed efficiently`。
///
/// 它不是鉴权，是**路由提示**：官方文档写的是「每个对话固定一个 UUID」——
/// 所以这里按「书 / 用途」分桶，同一个桶里始终同一个 UUID（换 UUID 会让它的
/// 路由缓存失效、首字变慢），不同桶互不干扰。
final Map<String, String> _openCodeSessions = {};

String _openCodeSessionFor(String scope) =>
    _openCodeSessions.putIfAbsent(scope.isEmpty ? 'default' : scope, _uuid4);

/// 会话桶。一本书（或一个用途）一个 —— 和 opencode 文档「每个对话固定一个 UUID」
/// 对齐；没有书上下文时（探测、设置页）按用途分，别让探测把正文的会话搅乱。
String _scopeOf(String bookId, String purpose) =>
    bookId.isNotEmpty ? 'book:$bookId' : 'purpose:$purpose';

/// RFC 4122 v4。不用 `snevol-<hex>` 是因为文档给的是 UUID 形态，
/// 上游换个校验口径就会把非 UUID 当非法会话拒掉。
String _uuid4() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40; // version 4
  b[8] = (b[8] & 0x3f) | 0x80; // variant 10xx
  String h(int i) => b[i].toRadixString(16).padLeft(2, '0');
  final s = [for (var i = 0; i < 16; i++) h(i)].join();
  return '${s.substring(0, 8)}-${s.substring(8, 12)}-${s.substring(12, 16)}-'
      '${s.substring(16, 20)}-${s.substring(20)}';
}

/// 发往上游的客户端标识。opencode 文档模板要求带 `User-Agent`，
/// 其余网关多一个头无害；值里带引擎版本，出问题能一眼看出是谁发的。
const String _userAgent = 'snevol-engine/$engineVersion (+dart)';

/// 不走 [LlmClient] 的调用方（上游模型清单、余额探针…）也要补齐 opencode
/// 要求的两个头。会话桶与 chat 共用一套，别另起一个。
Map<String, String> openCodeHeaders({String scope = 'purpose:models'}) => {
      'x-opencode-session': _openCodeSessionFor(scope),
      'user-agent': _userAgent,
    };

// ---------------------------------------------------------------- 类型

class LlmError implements Exception {
  LlmError(this.message, {this.code = 'upstream', this.retryable = false, this.status = 0});

  final String message;
  final String code;
  final bool retryable;
  final int status;

  @override
  String toString() => 'LlmError($code/$status): $message';
}

class Usage {
  const Usage({this.input = 0, this.output = 0, this.cached = 0});

  final int input;
  final int output;
  final int cached;

  static const Usage zero = Usage();

  Usage operator +(Usage o) =>
      Usage(input: input + o.input, output: output + o.output, cached: cached + o.cached);

  Map<String, Object?> toJson() => {'in': input, 'out': output, 'cached': cached};

  factory Usage.fromJson(Map<String, Object?> j) => Usage(
        input: (j['prompt_tokens'] as num?)?.toInt() ??
            (j['input_tokens'] as num?)?.toInt() ??
            0,
        output: (j['completion_tokens'] as num?)?.toInt() ??
            (j['output_tokens'] as num?)?.toInt() ??
            0,
        cached: ((j['prompt_tokens_details'] as Map?)?['cached_tokens'] as num?)
                ?.toInt() ??
            (j['cached_tokens'] as num?)?.toInt() ??
            0,
      );
}

class ToolCall {
  ToolCall({required this.id, required this.name, required this.arguments});

  final String id;
  final String name;
  final String arguments;

  Map<String, Object?> toJson() => {
        'id': id,
        'type': 'function',
        'function': {'name': name, 'arguments': arguments},
      };
}

class LlmReply {
  LlmReply({this.content = '', this.reasoning = '', this.toolCalls = const [],
      this.usage = Usage.zero, this.finish = '', this.provider = '', this.model = '',
      this.diag});

  final String content;
  final String reasoning;
  final List<ToolCall> toolCalls;
  final Usage usage;
  final String finish;
  final String provider;
  final String model;

  /// 这一轮流是怎么结束的。**以前没有这个东西**，于是「上游把连接关了」
  /// 与「模型说完了」在调用方看来完全相同（见 stream_diag.dart 的表格）。
  final StreamDiag? diag;
}

/// 流式增量：正文 / 思维链 / 工具调用（拼好的）/ 收尾。
class LlmDelta {
  LlmDelta({this.text = '', this.reasoning = '', this.toolCalls, this.reply, this.error});

  final String text;
  final String reasoning;
  final List<ToolCall>? toolCalls;

  /// 仅在最后一帧出现：完整回复（含 usage）。
  final LlmReply? reply;
  final LlmError? error;

  bool get done => reply != null || error != null;
}

// ---------------------------------------------------------------- 厂商声明

class ModelSpec {
  ModelSpec({
    required this.id,
    required this.apiId,
    required this.caps,
    required this.ctxIn,
    required this.ctxOut,
  });

  final String id;
  final String apiId;
  final List<String> caps;
  final int ctxIn;
  final int ctxOut;

  factory ModelSpec.fromJson(Map<String, Object?> j) {
    // api_id 是「上游认的名字」，缺省等于 id。用户目录里常常写成空串
    // （界面加了模型但没填 api_id），`?? ` 只挡 null 不挡 ""，于是发给上游的
    // model 是空字符串，网关回 400 `model must use provider/model format` ——
    // 看起来像端点写错，其实只是这里少了一个 isEmpty 判断。
    final id = '${j['id'] ?? ''}';
    final api = '${j['api_id'] ?? ''}'.trim();
    return ModelSpec(
      id: id,
      apiId: api.isEmpty ? id : api,
      caps: [for (final c in (j['caps'] as List?) ?? const []) '$c'],
      ctxIn: (j['ctx_in'] as num?)?.toInt() ?? 0,
      ctxOut: (j['ctx_out'] as num?)?.toInt() ?? 0,
    );
  }
}

class ProviderSpec {
  ProviderSpec({
    required this.id,
    required this.protocol,
    required this.baseUrl,
    required this.models,
    required this.quirks,
    this.keyRef = '',
    this.raw = const {},
  });

  final String id;
  final String protocol;
  final String baseUrl;
  final List<ModelSpec> models;
  final Map<String, Object?> quirks;

  /// 密钥文件名。厂商声明里写的是 `auth.key_ref`（如 `JETHUB_API_KEY`），
  /// 不是 provider id —— 按 id 找会一个都找不到，然后表现为"没有可用模型"。
  final String keyRef;

  /// 厂商声明的原始 JSON。界面侧（ProviderInfo/ModelInfo）读的字段比引擎
  /// 自己用的多（label、enabled、auth、notes、price、quality），
  /// 与其在 Dart 里再造一套模型，不如把原文透出去。
  final Map<String, Object?> raw;

  ModelSpec? model(String modelId) {
    for (final m in models) {
      if (m.id == modelId || m.apiId == modelId) return m;
    }
    return null;
  }

  factory ProviderSpec.fromJson(Map<String, Object?> j) => ProviderSpec(
        id: '${j['id'] ?? ''}',
        protocol: '${j['protocol'] ?? 'openai'}',
        baseUrl: '${j['base_url'] ?? ''}',
        models: [
          for (final m in (j['models'] as List?) ?? const [])
            ModelSpec.fromJson((m as Map).map((k, v) => MapEntry('$k', v))),
        ],
        quirks: ((j['quirks'] as Map?) ?? const {}).map((k, v) => MapEntry('$k', v)),
        keyRef: '${((j['auth'] as Map?) ?? const {})['key_ref'] ?? ''}',
        raw: j,
      );
}

/// 厂商目录：内置（engine/providers）+ 用户覆盖（home/providers）。
class Registry {
  Registry({required List<String> dirs, required this.keyDir, this.env = const {}})
      : _dirs = dirs;

  final List<String> _dirs;
  final String keyDir;
  final Map<String, String> env;
  final Map<String, ProviderSpec> _providers = {};
  final Map<String, String> _keys = {};
  final Map<String, String> _source = {};
  final List<String> _errors = [];

  /// 解析失败的声明文件（文件名 + 原因）。界面用它提示"这个 json 写错了"。
  List<String> get errors => List.unmodifiable(_errors);

  /// builtin = 随包发布的声明；overridden = 用户目录里的同名文件覆盖了它。
  String sourceOf(String id) => _source[id] ?? 'builtin';

  /// 用户目录（可写的那一层）。后读的覆盖先读的，所以它在最后。
  String get userProvidersDir => _dirs.isEmpty ? '' : _dirs.last;

  /// 写入一份厂商声明。手机/桌面共用这一个入口，避免两处各写一套路径。
  void saveProvider(Map<String, Object?> spec) {
    final id = '${spec['id'] ?? ''}'.trim();
    if (id.isEmpty) throw ArgumentError('id 不能为空');
    final dir = Directory(userProvidersDir)..createSync(recursive: true);
    final f = File(joinPath([dir.path, '$id.json']));
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(spec), flush: true);
    tmp.renameSync(f.path);
    reload();
  }

  /// 删除用户层的那份。内置的删不掉（删了下次启动又回来，等于骗人）。
  bool deleteProvider(String id) {
    if (sourceOf(id) == 'builtin') return false;
    final f = File(joinPath([userProvidersDir, '$id.json']));
    if (!f.existsSync()) return false;
    f.deleteSync();
    reload();
    return true;
  }

  /// 写密钥。文件名 = auth.key_ref（缺省 `<ID>_API_KEY`），
  /// 内容 `{"ref": ..., "key": ...}` —— 和桌面端落盘格式一致。
  void saveKey(String id, String key) {
    final spec = _providers[id];
    if (spec == null) throw ArgumentError('厂商不存在: $id');
    final ref = spec.keyRef.isNotEmpty ? spec.keyRef : '${id.toUpperCase()}_API_KEY';
    final dir = Directory(keyDir)..createSync(recursive: true);
    final f = File(joinPath([dir.path, '$ref.json']));
    f.writeAsStringSync(jsonEncode({'ref': ref, 'key': key}), flush: true);
    reload();
  }

  Iterable<ProviderSpec> get all => _providers.values;

  ProviderSpec? byId(String id) => _providers[id];

  String? keyFor(String id) {
    final spec = _providers[id];
    final ref = (spec?.keyRef.isNotEmpty ?? false)
        ? spec!.keyRef
        : '${id.toUpperCase()}_API_KEY';
    return _keys[ref] ?? _keys[id] ?? env[ref];
  }

  void reload() {
    _providers.clear();
    _keys.clear();
    _source.clear();
    _errors.clear();
    // 后读的覆盖先读的：用户目录排在最后
    for (var i = 0; i < _dirs.length; i++) {
      final dir = _dirs[i];
      final d = Directory(dir);
      if (!d.existsSync()) continue;
      for (final f in d.listSync().whereType<File>()) {
        if (!f.path.endsWith('.json')) continue;
        final data = jsonDecodeSafe(f);
        if (data == null) {
          // 写坏的声明不能静默跳过：用户会以为"厂商没配上"
          _errors.add('${f.path} → 不是合法 JSON');
          continue;
        }
        final spec = ProviderSpec.fromJson(data);
        if (spec.id.isEmpty) {
          _errors.add('${f.path} → 缺 id');
          continue;
        }
        // OpenAI 兼容协议下 `tools` 是**请求参数**，不是模型能力声明。
        // 声明文件里缺 tools 只说明标签没生成 —— 上一版是按厂商白名单给的
        // （`if provider in TOOL_PROVIDERS`），opencode 不在名单里，于是
        // 它背后 38 个真模型全被标成「不能调工具」。这里统一补上：
        // 能用不能用，让上游自己回答，别在本地把它筛掉。
        if (spec.protocol == 'openai') {
          for (final m in spec.models) {
            if (!m.caps.contains('chat')) m.caps.add('chat');
            if (!m.caps.contains('tools')) m.caps.add('tools');
          }
        }
        _providers[spec.id] = spec;
        // 后读的覆盖先读的，所以覆盖者的来源就是它的目录
        _source[spec.id] = i == 0 ? 'builtin' : 'overridden';
      }
    }
    final kd = Directory(keyDir);
    if (kd.existsSync()) {
      for (final f in kd.listSync().whereType<File>()) {
        if (!f.path.endsWith('.json')) continue;
        final data = jsonDecodeSafe(f);
        if (data == null) continue;
        final key = '${data['key'] ?? ''}';
        final ref = '${data['ref'] ?? _stem(f.path)}';
        if (key.isNotEmpty) _keys[ref] = key;
      }
    }
  }

  /// `jethub/buddy/deepseek-v4.1-flash` → (provider, modelId)
  (ProviderSpec, ModelSpec)? resolve(String modelRef) {
    final i = modelRef.indexOf('/');
    if (i <= 0 || i >= modelRef.length - 1) return null;
    final pid = modelRef.substring(0, i);
    final mid = modelRef.substring(i + 1);
    final spec = _providers[pid];
    if (spec == null) return null;
    final model = spec.model(mid);
    if (model == null) return null;
    return (spec, model);
  }

  /// 按能力挑候选（第一个是首选，其余是降级）。
  List<(ProviderSpec, ModelSpec)> candidates({
    String modelRef = '',
    List<String> caps = const ['chat'],
  }) {
    if (modelRef.isNotEmpty) {
      final hit = resolve(modelRef);
      if (hit == null) throw LlmError('模型不存在：$modelRef', code: 'bad_model');
      return [hit];
    }
    List<(ProviderSpec, ModelSpec)> pick(Set<String> need) => [
          for (final p in _providers.values)
            if (keyFor(p.id) != null)
              for (final m in p.models)
                if (need.every(m.caps.contains)) (p, m)
        ];

    final out = pick(caps.toSet());
    if (out.isNotEmpty) return out;
    // **退一步**：没有模型声明 `tools` 时，只要求能聊天。
    //
    // 能力标签是**声明**，不是能力本身 —— opencode 38 个模型只标了 1 个带 tools，
    // 而 deepseek-v4.1-flash 实测能正常调工具。声明漏标比能力缺失常见得多，
    // 所以宁可发给上游让它报错，也不要在这里默默筛成空列表（那会变成
    // 「没有可用的模型」，用户根本不知道是被标签挡掉的）。
    return pick({'chat'});
  }

  static String _stem(String path) =>
      path.replaceAll('\\', '/').split('/').last.replaceAll('.json', '');

  static Map<String, Object?>? jsonDecodeSafe(File f) {
    try {
      final text = f.readAsStringSync().trim();
      if (text.isEmpty) return null;
      final v = jsonDecode(text);
      if (v is! Map) return null;
      return v.map((k, x) => MapEntry('$k', x));
    } catch (_) {
      return null;
    }
  }
}

// ---------------------------------------------------------------- SSE

/// 返回可以安全解码的字节长度：末尾不完整的 UTF-8 字符不参与本次解码。
int _utf8SafeCut(List<int> b) {
  if (b.isEmpty) return 0;
  for (var back = 1; back <= 4 && back <= b.length; back++) {
    final c = b[b.length - back];
    if (c < 0x80) return b.length; // ASCII，边界在此
    if (c >= 0xC0) {
      final need = c >= 0xF0 ? 4 : (c >= 0xE0 ? 3 : 2);
      return back >= need ? b.length : b.length - back;
    }
    // 0x80..0xBF 是续字节，继续往前找首字节
  }
  return b.length;
}

/// 把一个字节流切成 SSE 帧（`data:` 行 + 空行分隔）。注释行与 event 行忽略。
///
/// [onLeftover] 在底层流结束时回调 `(丢弃字节数, 未收尾的尾巴文本)`：
/// - **丢弃字节**：`carry` 里那半个多字节字符。字符被从中间切开说明连接断在帧里。
/// - **尾巴文本**：没有空行收尾的最后一帧。它里面往往有真数据，所以下面会先
///   把它当正常帧解析一遍再回调 —— 旧实现直接丢掉，等于每次结束都少一点点。
Stream<String> sseData(Stream<List<int>> body,
    {void Function(int droppedBytes, String leftover)? onLeftover}) async* {
  final buf = StringBuffer();
  // **绝不能用「每块独立 utf8.decode」**：网络分片会从一个多字节字符中间切开，
  // 一个 3 字节的「"」被拆成三块 → 解出三个 U+FFFD（EF BF BD）写进正文。
  // 表现就是正文里出现「说���"……」。这里把不完整的尾巴留到下一块。
  var carry = <int>[];
  await for (final chunk in body) {
    final bytes = carry.isEmpty ? chunk : <int>[...carry, ...chunk];
    final cut = _utf8SafeCut(bytes);
    carry = cut < bytes.length ? bytes.sublist(cut) : <int>[];
    buf.write(utf8.decode(bytes.sublist(0, cut), allowMalformed: true));
    var text = buf.toString();
    var idx = text.indexOf('\n\n');
    while (idx >= 0) {
      final frame = text.substring(0, idx);
      text = text.substring(idx + 2);
      for (final line in frame.split('\n')) {
        final t = line.trimRight();
        if (t.startsWith('data:')) {
          final data = t.substring(5).trimLeft();
          if (data.isNotEmpty) yield data;
        }
      }
      idx = text.indexOf('\n\n');
    }
    buf
      ..clear()
      ..write(text);
  }
  // 流结束：最后一帧常常没有尾随空行（`[DONE]` 之后直接断）。旧实现把它连同
  // 半个多字节字符一起丢掉，而且**没有任何痕迹** —— 现在既解析又上报。
  final tail = buf.toString();
  if (tail.trim().isNotEmpty) {
    for (final line in tail.split('\n')) {
      final t = line.trimRight();
      if (t.startsWith('data:')) {
        final data = t.substring(5).trimLeft();
        if (data.isNotEmpty) yield data;
      }
    }
  }
  onLeftover?.call(carry.length, tail);
}

// ---------------------------------------------------------------- 调用

class LlmClient {
  /// 本轮思考强度：'' | low | medium | high。
  ///
  /// 由 http_api 在每次 /v1/agent/run 时按界面档位设置，`_baseBody` 优先用它；
  /// 没设就退回厂商声明里的 quirks.reasoning_effort。
  /// 之所以挂在实例上而不是逐层传参：agent 内部有十几处 llm.stream 调用，
  /// 逐层加参数会把签名撑爆；引擎是单用户单请求串行的，所以不存在串味。
  String requestEffort = '';

  LlmClient({
    required this.registry,
    this.usage,
    this.credits,
    this.timeout = const Duration(minutes: 5),
  });

  final Registry registry;
  final UsageLog? usage;

  /// 积分差分记账（可选）。只对走 JetHub 网关的模型有意义。
  final CreditLedger? credits;
  final Duration timeout;
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 30);

  /// 非流式调用（摘要 / 事实抽取这类"要么全有要么全无"的活）。
  Future<(LlmReply, ProviderSpec, ModelSpec)> call({
    String modelRef = '',
    required List<Map<String, Object?>> messages,
    List<String> caps = const ['chat'],
    double temperature = 0.7,
    int? maxTokens,
    String purpose = 'chat',
    String bookId = '',
    CancelToken? cancel,
    bool streamUsage = true,
    List<Map<String, Object?>>? tools,
  }) async {
    final chain = registry
        .candidates(modelRef: modelRef, caps: caps)
        .where((c) => _supports(c.$1, caps))
        .toList();
    if (chain.isEmpty) {
      final withKey = [
        for (final p in registry.all)
          if (registry.keyFor(p.id) != null) p.id
      ];
      throw LlmError(
          '没有可用的模型。model=${modelRef.isEmpty ? '(空)' : modelRef} '
          '需要的 caps=$caps 有密钥的厂商=${withKey.isEmpty ? '(一个都没有)' : withKey.join('/')}',
          code: 'no_model');
    }
    LlmError? last;
    for (final (spec, model) in chain) {
      final key = registry.keyFor(spec.id);
      if (key == null) continue;
      final watch = Stopwatch()..start();
      try {
        final reply = await _callOnce(
          spec, model, key, messages,
          temperature: temperature, maxTokens: maxTokens ?? model.ctxOut,
          stream: false, streamUsage: streamUsage, cancel: cancel, tools: tools,
          scope: _scopeOf(bookId, purpose),
        );
        _record(bookId, purpose, spec, model, watch.elapsedMilliseconds, reply.usage,
            diag: reply.diag);
        return (reply, spec, model);
      } on LlmError catch (e) {
        last = e;
        _record(bookId, purpose, spec, model, watch.elapsedMilliseconds, Usage.zero,
            ok: false, error: e.message);
        if (!e.retryable) rethrow;          // 鉴权错、模型不存在：换一家也没用
      }
    }
    throw last ?? LlmError('所有候选模型都失败', code: 'all_failed');
  }

  /// 流式调用：正文边收边发；结束时给一帧完整 reply（含 usage）。
  Stream<LlmDelta> stream({
    String modelRef = '',
    required List<Map<String, Object?>> messages,
    List<String> caps = const ['chat'],
    double temperature = 0.7,
    int? maxTokens,
    String purpose = 'chat',
    String bookId = '',
    CancelToken? cancel,
    bool streamUsage = true,
    List<Map<String, Object?>>? tools,
    /// 跳过这个模型（按 `model.id`），只用于「平台门」后的自动重试。
    ///
    /// 上游有时会把正文整段换成固定话术（见 `agent.dart` 的 gate 判定）。
    /// 同一条指令换个模型往往就过 —— 候选链里本来就有备选，不该让人手动换。
    String skipModel = '',
  }) async* {
    List<(ProviderSpec, ModelSpec)> chain;
    try {
      chain = registry
          .candidates(modelRef: modelRef, caps: caps)
          .where((c) => _supports(c.$1, caps))
          .toList();
    } on LlmError catch (e) {
      // 「模型不存在：xxx」不该冒成「引擎内部错误」—— 它是个可读的配置问题
      yield LlmDelta(error: e);
      return;
    }
    if (skipModel.isNotEmpty) {
      final alt = chain.where((c) => c.$2.id != skipModel).toList();
      if (alt.isNotEmpty) {
        chain = alt;
      } else {
        // 用户明确指定了模型（链里只有一个），跳掉就空了 —— 这时从同能力
        // 的候选池里另挑一个，否则「自动换模型」等于没有。
        final badChannel = skipModel.split('/').first;
        final pool = registry
            .candidates(caps: caps)
            .where((c) => c.$2.id != skipModel && _supports(c.$1, caps))
            .toList();
        if (pool.isNotEmpty) {
          // **优先跨通道**。实测（2026-11-15）：同一段内容 `buddy/*` 被平台
          // 换成固定英文拒答，`trae/DeepSeek-V4-Flash` 写出 896 字正文。
          // 门是按通道判的，换到同通道的另一个模型往往还是撞同一堵墙。
          final cross = pool
              .where((c) => c.$2.id.split('/').first != badChannel)
              .toList();
          chain = cross.isNotEmpty ? cross : pool;
        }
      }
    }
    if (chain.isEmpty) {
      // 只报一句「没有满足条件的模型」等于什么也没说：用户不知道是模型没选、
      // 还是密钥丢了。把现场一起带出来，截图就能定位。
      final withKey = [
        for (final p in registry.all)
          if (registry.keyFor(p.id) != null) p.id
      ];
      yield LlmDelta(error: LlmError(
          '没有可用的模型（协议/能力不匹配）。'
          'model=${modelRef.isEmpty ? '(空)' : modelRef} 需要的 caps=$caps '
          '有密钥的厂商=${withKey.isEmpty ? '(一个都没有)' : withKey.join('/')}',
          code: 'no_model'));
      return;
    }
    final (spec, model) = chain.first;
    final key = registry.keyFor(spec.id);
    if (key == null) {
      yield LlmDelta(error: LlmError('${spec.id} 没有密钥', code: 'no_key'));
      return;
    }
    final watch = Stopwatch()..start();
    final diag = StreamDiag();
    try {
      var accUsage = Usage.zero;
      var finish = '';
      final acc = StringBuffer();
      final reasoning = StringBuffer();
      final calls = <int, _CallAcc>{};

      await for (final delta in _streamOnce(
        spec, model, key, messages,
        temperature: temperature, maxTokens: maxTokens ?? model.ctxOut,
        streamUsage: streamUsage, cancel: cancel, tools: tools,
        diag: diag,
        scope: _scopeOf(bookId, purpose),
      )) {
        if (delta.text.isNotEmpty) {
          acc.write(delta.text);
          diag.chars += delta.text.length;
          if (diag.ttfbMs < 0) diag.ttfbMs = watch.elapsedMilliseconds;
          yield LlmDelta(text: delta.text);
        }
        if (delta.reasoning.isNotEmpty) {
          reasoning.write(delta.reasoning);
          yield LlmDelta(reasoning: delta.reasoning);
        }
        if (delta.calls != null) {
          for (final c in delta.calls!) {
            calls.putIfAbsent(c.index, () => _CallAcc());
            calls[c.index]!
              ..id = c.id.isEmpty ? calls[c.index]!.id : c.id
              ..name = c.name.isEmpty ? calls[c.index]!.name : c.name
              ..args.write(c.args);
          }
        }
        // 用量要**累加**：anthropic 把输入放在 message_start、输出放在 message_delta，
        // 直接取最后一帧会得到「入 0 出 21」这种半截数字。
        if (delta.usage != null) accUsage = accUsage + delta.usage!;
        if (delta.finish.isNotEmpty) finish = delta.finish;
      }

      final assembled = <ToolCall>[
        for (final e in calls.entries)
          if (e.value.name.isNotEmpty)
            ToolCall(id: e.value.id, name: e.value.name, arguments: e.value.args.toString()),
      ];
      diag
        ..ms = watch.elapsedMilliseconds
        ..finish = finish.isEmpty ? diag.finish : finish
        // 有 tool_calls 但没正文是正常形态（模型这一轮只决定调什么），
        // 不能判成 empty。只有「既不调工具、又没说话」才是真的空。
        ..cut = diag.cutReason(acc.toString(), allowEmpty: assembled.isNotEmpty) ?? '';
      final finalReply = LlmReply(
        content: acc.toString(),
        reasoning: reasoning.toString(),
        toolCalls: assembled,
        usage: accUsage,
        finish: finish,
        provider: spec.id,
        model: model.id,
        diag: diag,
      );
      _record(bookId, purpose, spec, model, watch.elapsedMilliseconds, finalReply.usage,
          diag: diag);
      yield LlmDelta(reply: finalReply);
    } on LlmError catch (e) {
      diag
        ..end = 'error'
        ..ms = watch.elapsedMilliseconds
        ..cut = 'error:${e.code}';
      _record(bookId, purpose, spec, model, watch.elapsedMilliseconds, Usage.zero,
          ok: false, error: e.message, diag: diag);
      yield LlmDelta(error: e);
    }
  }

  /// 这个厂商的协议能不能满足要求。
  ///
  /// anthropic 目前只做纯文本：工具调用是两套协议（content blocks / tool_use），
  /// 没做之前明确跳过，而不是发出去让模型答非所问。
  static bool _supports(ProviderSpec spec, List<String> caps) => switch (spec.protocol) {
        'openai' => true,
        // `vendor` 是「宿主渠道直连」（codebuddy / trae 这类），
        // 底下仍然是 OpenAI 兼容协议。不认它会让整家厂商被筛成空，
        // 表现是「没有可用的模型」，而真正的原因是没有密钥。
        'vendor' => true,
        'anthropic' => !caps.contains('tools'),
        _ => false,
      };

  /// 网关渠道藏在模型名里（`buddy/xxx`），与 Python 的 `channel_of` 同一口径。
  static String _channelOf(ProviderSpec spec, ModelSpec model) {
    if (spec.id != 'jethub') return '';
    final i = model.id.indexOf('/');
    return i <= 0 ? '' : model.id.substring(0, i);
  }

  void _record(String bookId, String purpose, ProviderSpec spec, ModelSpec model,
      int ms, Usage u, {bool ok = true, String error = '', StreamDiag? diag}) {
    final runId = usage?.append(CallRecord(
      bookId: bookId,
      purpose: purpose,
      provider: spec.id,
      model: model.id,
      ms: ms,
      inputTokens: u.input,
      outputTokens: u.output,
      cachedTokens: u.cached,
      ok: ok,
      error: error,
      finish: diag?.finish ?? '',
      streamEnd: diag?.end ?? '',
      frames: diag?.frames ?? 0,
      cut: diag?.cut ?? '',
      ts: DateTime.now().millisecondsSinceEpoch / 1000.0,
    ));
    if (!ok) return;
    // 后台结算：多读一次余额（0.3–1s），绝不能挡回复
    final ledger = credits;
    final channel = _channelOf(spec, model);
    if (ledger != null && channel.isNotEmpty && runId != null && runId > 0) {
      unawaited(ledger
          .settle(
            channel: channel,
            runId: runId,
            provider: spec.id,
            model: model.id,
            task: purpose,
            bookId: bookId,
          )
          .catchError((Object _) => null));
    }
  }

  Future<LlmReply> _callOnce(
    ProviderSpec spec,
    ModelSpec model,
    String key,
    List<Map<String, Object?>> messages, {
    required double temperature,
    required int maxTokens,
    required bool stream,
    required bool streamUsage,
    CancelToken? cancel,
    List<Map<String, Object?>>? tools,
    /// 会话桶（见 [_scopeOf]）：opencode 的 `x-opencode-session` 按它分。
    String scope = '',
  }) async {
    final watch = Stopwatch()..start();
    final body = _body(spec, model, messages,
        temperature: temperature, maxTokens: maxTokens, stream: false,
        streamUsage: false, tools: tools);
    final path = spec.protocol == 'anthropic' ? '/messages' : '/chat/completions';
    final (status, text) =
        await _post(spec, key, body, cancel: cancel, path: path, scope: scope);
    if (status >= 400) throw _httpError(status, text);
    final doc = jsonDecode(text);
    if (doc is! Map) throw LlmError('上游返回的不是 JSON 对象', code: 'protocol');
    if (spec.protocol == 'anthropic') {
      final blocks = (doc['content'] as List?) ?? const [];
      final buf = StringBuffer();
      for (final b in blocks) {
        if (b is Map && b['type'] == 'text') buf.write('${b['text'] ?? ''}');
      }
      final u = (doc['usage'] as Map?) ?? const {};
      final stop = '${doc['stop_reason'] ?? ''}';
      return LlmReply(
        content: buf.toString(),
        usage: Usage(
          input: (u['input_tokens'] as num?)?.toInt() ?? 0,
          output: (u['output_tokens'] as num?)?.toInt() ?? 0,
          cached: (u['cache_read_input_tokens'] as num?)?.toInt() ?? 0,
        ),
        finish: stop,
        provider: spec.id,
        model: model.id,
        // 非流式没有 SSE 可诊断，但 finish 同样是判据 —— 统一填上，
        // 让 usage.jsonl 的 `finish` 列对两种调用口径一致。
        diag: StreamDiag()
          ..frames = 1
          ..sawDone = true
          ..end = 'buffer'
          ..finish = stop
          ..ms = watch.elapsedMilliseconds,
      );
    }
    final choice = ((doc['choices'] as List?) ?? const []).firstOrNull;
    final msg = (choice is Map ? choice['message'] : null) as Map?;
    final calls = <ToolCall>[
      for (final c in (msg?['tool_calls'] as List?) ?? const [])
        ToolCall(
          id: '${(c as Map)['id'] ?? ''}',
          name: '${((c['function'] as Map?) ?? const {})['name'] ?? ''}',
          arguments: '${((c['function'] as Map?) ?? const {})['arguments'] ?? ''}',
        ),
    ];
    final finish = '${(choice is Map ? choice['finish_reason'] : '') ?? ''}';
    return LlmReply(
      content: '${msg?['content'] ?? ''}',
      reasoning: '${msg?['reasoning_content'] ?? ''}',
      toolCalls: calls,
      usage: Usage.fromJson(((doc['usage'] as Map?) ?? const {}).map((k, v) => MapEntry('$k', v))),
      finish: finish,
      provider: spec.id,
      model: model.id,
      diag: StreamDiag()
        ..frames = 1
        ..sawDone = true
        ..end = 'buffer'
        ..finish = finish
        ..ms = watch.elapsedMilliseconds,
    );
  }

  Stream<_Delta> _streamOnce(
    ProviderSpec spec,
    ModelSpec model,
    String key,
    List<Map<String, Object?>> messages, {
    required double temperature,
    required int maxTokens,
    required bool streamUsage,
    CancelToken? cancel,
    List<Map<String, Object?>>? tools,
    StreamDiag? diag,
    /// 会话桶（见 [_scopeOf]）：opencode 的 `x-opencode-session` 按它分。
    String scope = '',
  }) async* {
    final body = _body(spec, model, messages,
        temperature: temperature, maxTokens: maxTokens, stream: true,
        streamUsage: streamUsage, tools: tools);
    final path = spec.protocol == 'anthropic' ? '/messages' : '/chat/completions';
    final client = await _http.postUrl(Uri.parse('${_trim(spec.baseUrl)}$path'));
    client.headers.contentType = ContentType.json;
    if (spec.protocol == 'anthropic') {
      client.headers.set('x-api-key', key);
      client.headers.set('anthropic-version', '2023-06-01');
    } else {
      client.headers.set('authorization', 'Bearer $key');
    }
    _applyVendorHeaders(client, spec, scope: scope);
    final payload = utf8.encode(jsonEncode(body));
    client.add(payload);
    cancel?.onCancel(() {
      try {
        client.abort();
      } catch (_) {}
    });
    final resp = await client.close().timeout(timeout);
    if (resp.statusCode >= 400) {
      final text = await utf8.decoder.bind(resp).join();
      throw _httpError(resp.statusCode, text);
    }
    await for (final data in sseData(resp,
        onLeftover: (dropped, _) => diag?.dropped += dropped)) {
      diag?.frames += 1;
      if (data == '[DONE]') {
        // 协议层的「说完了」。**以前这里只是 break**，不留任何痕迹，
        // 于是「见到 [DONE]」与「流被关掉」在下游完全同形。
        diag
          ?..sawDone = true
          ..end = 'done';
        break;
      }
      Map<String, Object?>? doc;
      try {
        final v = jsonDecode(data);
        if (v is Map) doc = v.map((k, x) => MapEntry('$k', x));
      } catch (_) {
        continue;                                  // 半截帧丢掉，不要让整轮失败
      }
      if (doc == null) continue;
      if (doc['error'] != null) {
        final err = doc['error'];
        throw LlmError('${err is Map ? err['message'] : err}', code: 'upstream');
      }
      if (spec.protocol == 'anthropic') {
        final type = '${doc['type'] ?? ''}';
        if (type == 'message_start') {
          final u = ((doc['message'] as Map?)?['usage'] as Map?) ?? const {};
          yield _Delta(usage: Usage(
            input: (u['input_tokens'] as num?)?.toInt() ?? 0,
            output: (u['output_tokens'] as num?)?.toInt() ?? 0,
            cached: (u['cache_read_input_tokens'] as num?)?.toInt() ?? 0,
          ));
          continue;
        }
        if (type == 'content_block_delta') {
          final d = (doc['delta'] as Map?) ?? const {};
          if ('${d['type']}' == 'text_delta') {
            yield _Delta(text: '${d['text'] ?? ''}');
          }
          continue;
        }
        if (type == 'message_delta') {
          final u = (doc['usage'] as Map?) ?? const {};
          final stop = ((doc['delta'] as Map?) ?? const {})['stop_reason'];
          if (stop != null && '$stop'.isNotEmpty) diag?.finish = '$stop';
          yield _Delta(
            usage: Usage(output: (u['output_tokens'] as num?)?.toInt() ?? 0),
            finish: '${stop ?? ''}',
          );
          continue;
        }
        if (type == 'message_stop') {
          diag
            ?..sawDone = true
            ..end = 'done';
          break;
        }
        continue;
      }
      final usage = doc['usage'] is Map
          ? Usage.fromJson((doc['usage'] as Map).map((k, v) => MapEntry('$k', v)))
          : null;
      final choice = ((doc['choices'] as List?) ?? const []).firstOrNull;
      final delta = (choice is Map ? choice['delta'] : null) as Map?;
      final rawCalls = (delta?['tool_calls'] as List?) ?? const [];
      final f = '${(choice is Map ? choice['finish_reason'] : '') ?? ''}';
      if (f.isNotEmpty) diag?.finish = f;
      yield _Delta(
        text: '${delta?['content'] ?? ''}',
        reasoning: '${delta?['reasoning_content'] ?? ''}',
        calls: [
          for (final c in rawCalls)
            _CallFragment(
              index: (c is Map ? (c['index'] as num?)?.toInt() : 0) ?? 0,
              id: '${((c as Map)['id']) ?? ''}',
              name: '${(((c['function'] as Map?) ?? const {})['name']) ?? ''}',
              args: '${(((c['function'] as Map?) ?? const {})['arguments']) ?? ''}',
            ),
        ],
        usage: usage,
        finish: f,
      );
    }
  }

  /// 上游接受的**最小编码预算**。
  ///
  /// 实测（opencode / gpt-5.6-luna、gpt-6-luna）：`max_tokens` 会被映射成
  /// `max_output_tokens`，低于 16 直接 400 `integer_below_min_value` ——
  /// 探测发 8 的那次就是这么被拒的。夹到 16 对别的模型无副作用。
  static const int _minMaxTokens = 16;

  Map<String, Object?> _body(
    ProviderSpec spec,
    ModelSpec model,
    List<Map<String, Object?>> messages, {
    required double temperature,
    required int maxTokens,
    required bool stream,
    required bool streamUsage,
    List<Map<String, Object?>>? tools,
  }) {
    if (spec.protocol == 'anthropic') {
      final system = <String>[];
      final turns = <Map<String, Object?>>[];
      for (final m in messages) {
        final role = '${m['role'] ?? 'user'}';
        final content = '${m['content'] ?? ''}';
        if (role == 'system' || role == 'developer') {
          system.add(content);
        } else {
          turns.add({'role': role == 'assistant' ? 'assistant' : 'user',
                     'content': content});
        }
      }
      return {
        'model': model.apiId,
        'max_tokens': maxTokens <= 0 ? 4096 : (maxTokens < _minMaxTokens ? _minMaxTokens : maxTokens),
        if (system.isNotEmpty) 'system': system.join('\n\n'),
        'messages': turns,
        'temperature': temperature,
        if (stream) 'stream': true,
      };
    }
    final body = <String, Object?>{
      'model': model.apiId,
      'messages': [for (final m in messages) _normalizeMessage(m, spec)],
      if (!_skipTemperature(spec)) 'temperature': temperature,
      'max_tokens': maxTokens <= 0 ? 4096 : (maxTokens < _minMaxTokens ? _minMaxTokens : maxTokens),
      if (stream) 'stream': true,
      // 有的网关不认识 stream_options，直接 400 —— 由厂商声明决定要不要带
      if (stream && streamUsage && spec.quirks['stream_usage'] == true)
        'stream_options': {'include_usage': true},
      if (tools != null && tools.isNotEmpty) ...{
        'tools': tools,
        'tool_choice': 'auto',
      },
      // 思考开关：写作这类"直接产出文字"的活不需要长思考，而实测长上下文
      // 会触发几十秒的首字延迟（见 docs/WRITE_PIPELINE.md）。
      // 由厂商声明决定带不带 —— 不认这个参数的网关会 400，所以不能默认发。
      // 界面档位优先，没有就用厂商声明的默认值。
      // 这两个值不是一回事：quirks 是"这家能不能收这个参数"，effort 是"这次要几档"。
      if (requestEffort.isNotEmpty)
        'reasoning_effort': requestEffort
      else if (spec.quirks['reasoning_effort'] != null)
        'reasoning_effort': spec.quirks['reasoning_effort'],
      // 另一种形态：部分网关只认 anthropic 风格的显式预算。
      if (spec.quirks['thinking_budget'] != null)
        'thinking': {
          'type': 'enabled',
          'budget_tokens': spec.quirks['thinking_budget'],
        },
      if (spec.quirks['thinking_disabled'] == true)
        'thinking': {'type': 'disabled'},
    };
    return body;
  }

  Map<String, Object?> _normalizeMessage(Map<String, Object?> m, ProviderSpec spec) {
    final out = Map<String, Object?>.from(m);
    // 少数新模型用 `developer` 取代 `system`，老网关见了直接 400
    if (out['role'] == 'developer' && spec.quirks['rewrite_developer'] != false) {
      out['role'] = 'system';
    }
    return out;
  }

  /// 按**主机名**补厂商要求的头，不靠每个模型单独配 —— 换模型、加模型都不会再踩。
  ///
  /// 顺序：先放 `quirks.headers` 里声明的静态头，再补按主机名推断的。后者不覆盖前者。
  void _applyVendorHeaders(HttpClientRequest req, ProviderSpec spec,
      {String scope = ''}) {
    final extra = spec.quirks['headers'];
    var declaredUa = false;
    if (extra is Map) {
      for (final e in extra.entries) {
        final name = '${e.key}';
        if (name.toLowerCase() == 'user-agent') declaredUa = true;
        req.headers.set(name, '${e.value}');
      }
    }
    // 声明里没写才补：Dart 的 HttpClient 默认会带 `Dart/x.y (dart:io)`，
    // 那个标识在上游风控眼里等于"裸脚本"，opencode 文档也要求显式 UA。
    if (!declaredUa) req.headers.set('user-agent', _userAgent);
    if (_isOpenCode(spec) && req.headers.value('x-opencode-session') == null) {
      req.headers.set('x-opencode-session', _openCodeSessionFor(scope));
    }
  }

  /// opencode 是聚合网关，背后几十个上游模型各有各的规矩：有的只接受
  /// `temperature=1`，别的值直接 400。逐个模型试探不现实，网关层统一不发，
  /// 用上游默认值 —— 写正文要的发挥空间，默认值本来就够。
  bool _skipTemperature(ProviderSpec spec) =>
      spec.quirks['no_temperature'] == true || _isOpenCode(spec);

  /// 主机名判断之外，允许厂商声明里用 `quirks.x_opencode_session: true` 显式打开 ——
  /// 这样测试可以把 base_url 指向本地假上游，仍然走同一条代码路径。
  bool _isOpenCode(ProviderSpec spec) =>
      spec.baseUrl.contains('opencode.ai') ||
      spec.quirks['x_opencode_session'] == true;

  Future<(int, String)> _post(ProviderSpec spec, String key, Map<String, Object?> body,
      {CancelToken? cancel, String path = '/chat/completions', String scope = ''}) async {
    final client = await _http.postUrl(Uri.parse('${_trim(spec.baseUrl)}$path'));
    if (spec.protocol == 'anthropic') {
      client.headers.set('x-api-key', key);
      client.headers.set('anthropic-version', '2023-06-01');
    }
    client.headers.contentType = ContentType.json;
    if (spec.protocol != 'anthropic') {
      client.headers.set('authorization', 'Bearer $key');
    }
    _applyVendorHeaders(client, spec, scope: scope);
    client.add(utf8.encode(jsonEncode(body)));
    cancel?.onCancel(() {
      try {
        client.abort();
      } catch (_) {}
    });
    final resp = await client.close().timeout(timeout);
    final text = await utf8.decoder.bind(resp).join();
    return (resp.statusCode, text);
  }

  LlmError _httpError(int status, String text) {
    var message = text.length > 300 ? text.substring(0, 300) : text;
    try {
      final doc = jsonDecode(text);
      final err = doc is Map ? doc['error'] : null;
      if (err is Map && err['message'] != null) message = '${err['message']}';
    } catch (_) {}
    // 地域限制也是 403，但它跟"密钥错了"是两回事：前者换密钥没用，
    // 后者换 key 才有用。混成 auth 会让人一直去翻密钥。
    final region = status == 403 &&
        (text.contains('RegionError') || text.contains('not available in your country'));
    final code = region
        ? 'region'
        : switch (status) {
            401 || 403 => 'auth',
            404 => 'bad_model',
            429 => 'rate_limit',
            >= 500 => 'upstream',
            _ => 'bad_request',
          };
    return LlmError(message,
        code: code, status: status,
        retryable: code == 'rate_limit' || code == 'upstream');
  }

  static String _trim(String base) =>
      base.endsWith('/') ? base.substring(0, base.length - 1) : base;

  void close() => _http.close(force: true);
}

class _CallAcc {
  String id = '';
  String name = '';
  final StringBuffer args = StringBuffer();
}

class _CallFragment {
  _CallFragment({required this.index, required this.id, required this.name, required this.args});

  final int index;
  final String id;
  final String name;
  final String args;
}

class _Delta {
  _Delta({this.text = '', this.reasoning = '', this.calls, this.usage, this.finish = ''});

  final String text;
  final String reasoning;
  final List<_CallFragment>? calls;
  final Usage? usage;
  final String finish;
}

extension _FirstOrNull<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
