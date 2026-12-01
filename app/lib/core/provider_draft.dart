import '../core/models.dart';

/// 编辑期的可变副本。后端返回的 ProviderInfo 是只读视图，表单需要就地改。
class ModelDraft {
  ModelDraft({
    required this.id,
    this.apiId = '',
    this.label = '',
    this.ctxIn = 32768,
    this.ctxOut = 4096,
    List<String>? caps,
    this.priceIn = 0,
    this.priceOut = 0,
    Map<String, int>? quality,
  })  : caps = caps ?? <String>[],
        quality = quality ?? <String, int>{};

  String id;

  /// 发给上游的名字（网关常见要求 provider/model）。留空 = 与 id 相同。
  String apiId;
  String label;
  int ctxIn;
  int ctxOut;
  List<String> caps;
  double priceIn;
  double priceOut;
  Map<String, int> quality;

  factory ModelDraft.blank() => ModelDraft(id: '');

  /// 从上游清单加进来时用的默认值。
  /// 关键是别让 caps 空着 —— 空 caps 永远不会被路由选中，模型等于白加。
  factory ModelDraft.fromUpstream(String upstreamId) {
    final s = upstreamId.toLowerCase();
    final caps = <String>['chat'];

    // 主流大模型家族：能写长文、能出 JSON
    if (RegExp(
      r'kimi|glm|qwen|deepseek|gpt-|claude|gemini|llama|mimo|hunyuan|doubao|seed|minimax|step-|grok|o[34]|ernie|spark',
    ).hasMatch(s)) {
      caps.addAll(['long_form', 'json']);
    }
    if (s.contains('code')) caps.add('tools');
    if (s.contains('think') || s.contains('reason') || s.endsWith('-r1')) {
      caps.add('reasoning');
    }

    var ctx = 128000;
    if (s.contains('kimi')) ctx = 200000;
    if (s.contains('gemini')) ctx = 1000000;
    if (s.contains('claude')) ctx = 200000;

    return ModelDraft(
      id: upstreamId,
      apiId: upstreamId,
      label: upstreamId,
      ctxIn: ctx,
      ctxOut: 16000,
      caps: caps,
    );
  }

  factory ModelDraft.from(ModelInfo m) => ModelDraft(
        id: m.id,
        apiId: m.apiId,
        label: m.label,
        ctxIn: m.ctxIn,
        ctxOut: m.ctxOut,
        caps: [...m.caps],
        priceIn: m.priceIn,
        priceOut: m.priceOut,
        quality: {...m.quality},
      );

  Map<String, dynamic> toJson() => {
        'id': id.trim(),
        'api_id': apiId.trim(),
        'label': label.trim(),
        'ctx_in': ctxIn,
        'ctx_out': ctxOut,
        'caps': caps,
        'price': {'input': priceIn, 'output': priceOut, 'cached_input': 0},
        'quality': quality,
        'deprecated': false,
      };
}

class ProviderDraft {
  ProviderDraft({
    required this.id,
    this.label = '',
    this.protocol = 'openai',
    this.baseUrl = '',
    this.enabled = true,
    this.authType = 'bearer',
    this.keyRef = '',
    List<ModelDraft>? models,
    this.notes = '',
    Map<String, dynamic>? quirks,
  })  : models = models ?? <ModelDraft>[],
        quirks = quirks ?? <String, dynamic>{};

  String id;
  String label;
  String protocol;
  String baseUrl;
  bool enabled;
  String authType;
  String keyRef;
  String notes;
  List<ModelDraft> models;

  /// 声明里原有的 `quirks`。保存时**原样带回去**，只在缺键时补协议默认值。
  Map<String, dynamic> quirks;

  /// builtin | custom | overridden —— 决定能否从界面删除
  String source = 'builtin';

  bool get isCustom => source != 'builtin';

  /// 用户新输入的密钥；空串表示不改。
  String keyInput = '';
  String keyMasked = '';

  factory ProviderDraft.blank() => ProviderDraft(
        id: '',
        label: '',
        protocol: 'openai',
        baseUrl: 'https://',
        models: [ModelDraft.blank()],
      );

  factory ProviderDraft.from(ProviderInfo p) {
    final d = ProviderDraft(
      id: p.id,
      label: p.label,
      protocol: p.protocol,
      baseUrl: p.baseUrl,
      enabled: p.enabled,
      authType: p.authType,
      keyRef: p.keyRef,
      models: p.models.map(ModelDraft.from).toList(),
      notes: p.notes,
      quirks: p.quirks,
    );
    d.source = p.source;
    d.keyMasked = p.keyMasked;
    return d;
  }

  Map<String, dynamic> toJson() => {
        'id': id.trim(),
        'label': label.trim(),
        'protocol': protocol,
        'base_url': baseUrl.trim(),
        'enabled': enabled,
        'auth': {
          'type': authType,
          'header': authType == 'header' ? 'x-api-key' : 'authorization',
          'prefix': authType == 'bearer' ? 'Bearer ' : '',
          'key_ref': keyRef.trim(),
        },
        'models': models.map((m) => m.toJson()).toList(),
        // quirks 先原样带回来，再补协议默认值：以前这里整块重写，
        // 于是「编辑一次厂商」就把 no_temperature / headers / thinking_*
        // 这些声明里精心写的开关悄悄删了 —— 存盘上看不出来，行为突然变了。
        'quirks': {
          ...quirks,
          if (protocol == 'openai') ...{
            'max_tokens_field': quirks['max_tokens_field'] ?? 'max_tokens',
            'stream_usage': quirks['stream_usage'] ?? true,
            'json_mode': quirks['json_mode'] ?? 'native',
          },
          // 生图端点路径：不写的话 ImageGenService 也会按默认值拼，
          // 但自己建的方舟厂商应当带上，免得以后换路径还要改代码。
          if (protocol == 'ark') ...{
            'images_path': quirks['images_path'] ?? '/images/generations',
            'postpaid_base': quirks['postpaid_base'] ??
                'https://ark.cn-beijing.volces.com/api/v3',
          },
        },
        'notes': notes,
      };

  /// 提交前的本地校验，避免把明显错误的配置写进磁盘。
  String? validate() {
    if (id.trim().isEmpty) return '厂商 id 不能为空';
    if (!RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(id.trim())) {
      return 'id 只能用小写字母、数字、下划线和连字符';
    }
    if (baseUrl.trim().isEmpty || !baseUrl.trim().startsWith('http')) {
      return 'Base URL 必须以 http(s):// 开头';
    }
    if (models.isEmpty) return '至少要有一个模型';
    for (final m in models) {
      if (m.id.trim().isEmpty) return '有模型没填 id';
      if (m.ctxIn <= 0) return '模型 ${m.id} 的上下文长度必须大于 0';
    }
    final ids = models.map((m) => m.id.trim()).toList();
    if (ids.toSet().length != ids.length) return '模型 id 有重复';
    return null;
  }
}
