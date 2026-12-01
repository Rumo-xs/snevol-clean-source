/// 正文插图：调生图模型，把结果落进这本书的 `images/`，返回能直接粘进正文的标记。
///
/// 只做一条协议 —— **火山方舟 / OpenAI 形状的 `POST {base}/images/generations`**。
/// 这不是偷懒：seedream、OpenAI Images、大多数自建网关都是这个形状
/// （`{model, prompt, size}` → `data[].url | b64_json`）。HTTP 细节在
/// [image_gen_http.dart]，这里只负责「选谁 → 发什么 → 存哪」。
///
/// 为什么单独一条路、不走 [LlmClient]：那条是 SSE 流式 chat，
/// 生图是「一问一答 + 一个二进制文件」，硬塞进流式管线只会让两边都变形。
library;

import 'dart:convert';
import 'dart:io';

import 'book_assets.dart';
import 'image_gen_http.dart';
import 'llm.dart';
import 'store_api.dart';

export 'image_gen_http.dart' show ImageGenError;

/// 一张已经进库的插图。
class Illustration {
  Illustration({
    required this.id,
    required this.file,
    required this.path,
    required this.title,
    required this.model,
    required this.size,
    required this.ms,
    this.usage = const {},
  });

  final String id;
  final String file;
  final String path;
  final String title;
  final String model;
  final String size;
  final int ms;
  final Map<String, Object?> usage;

  /// 粘进正文就是这个标记，`InlineImageLayer` 会在行尾把它显成缩略块。
  String get markdown => '![$title](images/$file)';

  Map<String, Object?> toJson() => {
        'id': id,
        'file': file,
        'path': path,
        'title': title,
        'markdown': markdown,
        'model': model,
        'size': size,
        'ms': ms,
        'usage': usage,
      };
}

class ImageGenService {
  ImageGenService({required this.store, required this.registry});

  final StoreApi store;
  final Registry registry;

  late final BookAssets assets = BookAssets(store);

  /// 可选的生图模型：厂商要有 key，模型要带 `image` 能力。
  /// 界面下拉直接吃这个列表 —— 不在这里过滤，前端就得自己猜哪家能生图。
  List<Map<String, Object?>> models() {
    final out = <Map<String, Object?>>[];
    for (final p in registry.all) {
      final hasKey = registry.keyFor(p.id) != null;
      final authNone = '${((p.raw['auth'] as Map?) ?? const {})['type'] ?? 'bearer'}' == 'none';
      if (!hasKey && !authNone) continue;
      for (final m in p.models) {
        if (!m.caps.contains('image')) continue;
        out.add({
          'provider': p.id,
          'provider_label': _label(p),
          'id': m.id,
          'label': _labelOf(p, m.id),
          'sizes': _sizesOf(p, m.id),
          'ready': hasKey || authNone,
        });
      }
    }
    return out;
  }

  Future<Illustration> generate({
    required String projectId,
    String provider = '',
    String model = '',
    required String prompt,
    String size = '2K',
    String title = '',
    String format = 'png',
    Duration timeout = const Duration(seconds: 240),

    /// 界面路径必须显式带模型：以前 provider/model 任一为空就偷偷挑第一个
    /// （正好是 5-0-pro），用户在浮条里选了 flash 却出了 pro 的图，
    /// 而且没有任何提示。agent 工具才是"不指定就默认"，见 tools.dart。
    bool strictModel = false,
  }) async {
    final text = prompt.trim();
    if (text.isEmpty) throw ImageGenError('empty', '提示词是空的');
    if (projectId.trim().isEmpty) throw ImageGenError('no_provider', '没有指定是哪本书');
    if (strictModel && (provider.trim().isEmpty || model.trim().isEmpty)) {
      throw ImageGenError('no_model', '没有指定生图模型',
          hint: '请在生图条里选一个模型再点生图；不会替你换成默认的 5.0 Pro');
    }

    final pick = _pick(provider, model);
    final spec = pick.$1;
    final mid = pick.$2;
    final key = registry.keyFor(spec.id) ?? '';
    final authType = '${((spec.raw['auth'] as Map?) ?? const {})['type'] ?? 'bearer'}';
    if (key.isEmpty && authType != 'none') {
      throw ImageGenError('no_key', '${_label(spec)} 还没配密钥',
          hint: '设置 › 模型厂商 › ${_label(spec)} › 配置密钥');
    }

    final base = _trimSlash(spec.baseUrl.isEmpty ? '${spec.raw['base_url'] ?? ''}' : spec.baseUrl);
    final apiId = spec.model(mid)?.apiId.isNotEmpty == true
        ? spec.model(mid)!.apiId
        : mid;

    final sw = Stopwatch()..start();
    final data = await postImages(
      url: _endpoint(base, spec),
      key: key,
      timeout: timeout,
      body: {
        'model': apiId,
        'prompt': text,
        'size': size,
        'output_format': format,
        // 水印默认关：这是给正文配的插图，不是平台宣传图。
        'watermark': false,
        'response_format': 'url',
      },
    );

    final items = (data['data'] as List?) ?? const [];
    if (items.isEmpty) {
      final brief = jsonEncode(data);
      throw ImageGenError('upstream', '上游没返回图片',
          hint: brief.length > 300 ? brief.substring(0, 300) : brief);
    }
    final first = (items.first as Map).map((k, v) => MapEntry('$k', v));
    final bytes = await fetchImage(
      '${first['url'] ?? ''}',
      b64: '${first['b64_json'] ?? ''}',
      timeout: timeout,
    );

    // 先落在 images/ 下的临时名，再交给 BookAssets 入库 —— 索引只有一个入口在写。
    final dir = Directory(assets.imagesDir(projectId))..createSync(recursive: true);
    final tmp = File('${dir.path}/.tmp-${DateTime.now().millisecondsSinceEpoch}.$format');
    tmp.writeAsBytesSync(bytes, flush: true);
    Map<String, Object?> row;
    try {
      row = assets.addImage(projectId, tmp.path,
          title: title.trim(), tags: const ['ai', 'illustration']);
    } finally {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }

    return Illustration(
      id: '${row['id']}',
      file: '${row['file']}',
      path: '${row['path']}',
      title: '${row['title']}',
      model: apiId,
      size: '${first['size'] ?? size}',
      ms: sw.elapsedMilliseconds,
      usage: (data['usage'] as Map?)?.map((k, v) => MapEntry('$k', v)) ?? const {},
    );
  }

  // ---------------- 内部 ----------------

  /// 选哪个厂商+模型：显式指定 > 第一个有 key 的图片模型。
  (ProviderSpec, String) _pick(String provider, String model) {
    if (provider.isNotEmpty) {
      final spec = registry.byId(provider);
      if (spec == null) {
        throw ImageGenError('no_provider', '没有这个厂商：$provider', hint: '设置 › 模型厂商 里添加');
      }
      final id = model.isNotEmpty ? model : _firstImageModel(spec);
      if (id.isEmpty) {
        throw ImageGenError('no_model', '${_label(spec)} 没有配生图模型',
            hint: '加一个带「图片生成」能力的模型，如 doubao-seedream-5-0-pro');
      }
      return (spec, id);
    }
    for (final p in registry.all) {
      if (registry.keyFor(p.id) == null) continue;
      for (final m in p.models) {
        if (m.caps.contains('image')) return (p, m.id);
      }
    }
    throw ImageGenError('no_provider', '还没有可用的生图模型',
        hint: '设置 › 模型厂商 › 火山方舟 › 配置密钥（模型已内置）');
  }

  String _endpoint(String base, ProviderSpec spec) {
    if (base.contains('/images/generations')) return base;
    final path = '${spec.quirks['images_path'] ?? '/images/generations'}';
    return path.startsWith('/') ? '$base$path' : '$base/$path';
  }

  String _label(ProviderSpec p) => '${p.raw['label'] ?? p.id}';

  String _firstImageModel(ProviderSpec p) {
    for (final m in p.models) {
      if (m.caps.contains('image')) return m.id;
    }
    return '';
  }

  String _labelOf(ProviderSpec p, String modelId) {
    for (final m in (p.raw['models'] as List? ?? const [])) {
      if (m is Map && '${m['id']}' == modelId) return '${m['label'] ?? modelId}';
    }
    return modelId;
  }

  List<String> _sizesOf(ProviderSpec p, String modelId) {
    for (final m in (p.raw['models'] as List? ?? const [])) {
      if (m is Map && '${m['id']}' == modelId) {
        final q = (m['quirks'] as Map?) ?? const {};
        final s = (q['sizes'] as List?) ?? const [];
        if (s.isNotEmpty) return [for (final x in s) '$x'];
      }
    }
    return const ['1K', '1.5K', '2K'];
  }

  static String _trimSlash(String s) => s.endsWith('/') ? s.substring(0, s.length - 1) : s;
}
