/// 云 TTS 请求。两条协议，够用且不混：
///
/// 1. `openai-speech` —— `POST {base}/audio/speech`，返回二进制音频。
///    硅基流动（CosyVoice）、OpenAI、大多数自建网关。
/// 2. `mimo-chat` —— 小米 MiMo：`POST {base}/chat/completions`，
///    文本放在 `messages[].content`，音频以 base64 放在
///    `choices[0].message.audio.data`。声音克隆就是把参考音频的 base64
///    塞进 `audio.voice`。
///
/// 为什么不去做一套「万能参数映射」：这两家的字段名、位置、返回结构
/// 全都不一样，硬套一层映射表，出问题时谁都看不懂。
library;

import 'dart:convert';
import 'dart:io';

import 'llm.dart';

class TtsError implements Exception {
  TtsError(this.code, this.message, {this.status = 0});

  /// no_key / no_provider / unsupported / upstream / timeout / empty
  final String code;
  final String message;
  final int status;

  @override
  String toString() => message;

  Map<String, Object?> toJson() => {'code': code, 'message': message, 'status': status};
}

class TtsAudio {
  const TtsAudio(this.bytes, {this.format = 'mp3'});
  final List<int> bytes;
  final String format;
}

/// 调一次云合成。
Future<TtsAudio> synthCloud({
  required Registry registry,
  required String providerId,
  required String model,
  required String voice,
  required String text,
  double speed = 1.0,
  String format = 'mp3',
  String voicePrompt = '',
  String protocol = '',
  Duration timeout = const Duration(seconds: 120),
}) async {
  final spec = registry.byId(providerId);
  if (spec == null) {
    throw TtsError('no_provider', '没有这个厂商：$providerId');
  }
  final key = registry.keyFor(providerId);
  final authType = '${((spec.raw['auth'] as Map?) ?? const {})['type'] ?? 'bearer'}';
  final noKeyOk = authType == 'none';
  if ((key == null || key.isEmpty) && !noKeyOk) {
    throw TtsError('no_key', '${spec.raw['label'] ?? providerId} 还没配密钥');
  }
  if (text.trim().isEmpty) {
    throw TtsError('empty', '这一段是空的');
  }

  final proto = protocol.isNotEmpty ? protocol : _inferProtocol(spec);
  final base = _trimSlash(spec.baseUrl.isEmpty ? '${spec.raw['base_url'] ?? ''}' : spec.baseUrl);
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);

  try {
    if (proto == 'mimo-chat') {
      return await _mimoChat(
        client: client,
        base: base,
        key: key ?? '',
        spec: spec,
        model: model.isEmpty ? _defaultMimoModel(spec) : model,
        voice: voice,
        text: text,
        prompt: voicePrompt,
        format: format,
        timeout: timeout,
      );
    }
    if (proto != 'openai-speech') {
      throw TtsError('unsupported', '未知的语音合成协议：$proto');
    }
    return await _openAiSpeech(
      client: client,
      base: base,
      key: key ?? '',
      spec: spec,
      model: model,
      voice: voice,
      text: text,
      speed: speed,
      format: format,
      timeout: timeout,
    );
  } on TtsError {
    rethrow;
  } on SocketException catch (e) {
    throw TtsError('timeout', '连不上 ${spec.raw['label'] ?? providerId}：${e.message}');
  } catch (e) {
    throw TtsError('upstream', '语音合成失败：$e');
  } finally {
    client.close(force: true);
  }
}

Future<TtsAudio> _openAiSpeech({
  required HttpClient client,
  required String base,
  required String key,
  required ProviderSpec spec,
  required String model,
  required String voice,
  required String text,
  required double speed,
  required String format,
  required Duration timeout,
}) async {
  final req = await client.postUrl(Uri.parse('$base/audio/speech')).timeout(timeout);
  _applyAuth(req, spec, key);
  req.headers.contentType = ContentType.json;
  req.headers.set('Accept', 'audio/*');
  final payload = <String, Object?>{
    'model': model.isEmpty ? _defaultModel(spec) : model,
    'input': text,
    'voice': voice,
    'response_format': format,
    if (speed > 0 && (speed - 1.0).abs() > 0.001) 'speed': speed,
  };
  req.add(utf8.encode(jsonEncode(payload)));
  final res = await req.close().timeout(timeout);
  final bytes = await _readBytes(res);
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw TtsError(
      res.statusCode == 401 || res.statusCode == 403 ? 'no_key' : 'upstream',
      _briefError(bytes, res.statusCode),
      status: res.statusCode,
    );
  }
  if (bytes.isEmpty) throw TtsError('empty', '云服务返回了空音频');
  final ct = res.headers.contentType?.mimeType ?? '';
  if (ct.contains('json')) throw TtsError('upstream', _briefError(bytes, 200), status: 200);
  return TtsAudio(bytes, format: ct.contains('wav') ? 'wav' : format);
}

/// 小米 MiMo：对话式请求，音频在 JSON 里（base64）。
Future<TtsAudio> _mimoChat({
  required HttpClient client,
  required String base,
  required String key,
  required ProviderSpec spec,
  required String model,
  required String voice,
  required String text,
  required String prompt,
  required String format,
  required Duration timeout,
}) async {
  final path = '${(spec.raw['tts'] as Map?)?['path'] ?? '/chat/completions'}';
  final req = await client.postUrl(Uri.parse('$base$path')).timeout(timeout);
  _applyAuth(req, spec, key);
  req.headers.contentType = ContentType.json;
  req.headers.set('Accept', 'application/json');

  final messages = <Map<String, Object?>>[];
  if (prompt.trim().isNotEmpty) {
    messages.add({'role': 'user', 'content': prompt.trim()});
  }
  if (text.trim().isNotEmpty) {
    messages.add({'role': 'assistant', 'content': text});
  }
  final body = <String, Object?>{
    'model': model,
    'messages': messages,
    'audio': {
      'format': format == 'wav' ? 'wav' : 'mp3',
      // 预置音色 id 或参考音频的 base64 —— 由上层决定传哪一种
      if (voice.isNotEmpty) 'voice': voice,
    },
  };
  req.add(utf8.encode(jsonEncode(body)));

  final res = await req.close().timeout(timeout);
  final bytes = await _readBytes(res);
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw TtsError(
      res.statusCode == 401 || res.statusCode == 403 ? 'no_key' : 'upstream',
      _briefError(bytes, res.statusCode),
      status: res.statusCode,
    );
  }
  Map<String, dynamic> data;
  try {
    data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  } catch (_) {
    throw TtsError('upstream', '返回的不是 JSON：${_briefError(bytes, 200)}');
  }
  final choices = data['choices'];
  if (choices is! List || choices.isEmpty) {
    throw TtsError('upstream', '没有 choices：${_briefError(bytes, 200)}');
  }
  final msg = (choices.first as Map)['message'] as Map?;
  final audio = msg?['audio'] as Map?;
  final b64 = '${audio?['data'] ?? ''}';
  if (b64.isEmpty) {
    throw TtsError('empty', '响应里没有 audio.data');
  }
  return TtsAudio(base64Decode(b64), format: format);
}

void _applyAuth(HttpClientRequest req, ProviderSpec spec, String key) {
  final auth = (spec.raw['auth'] as Map?) ?? const {};
  final type = '${auth['type'] ?? 'bearer'}';
  final header = '${auth['header'] ?? 'authorization'}';
  final prefix = '${auth['prefix'] ?? 'Bearer '}';
  if (type == 'none' || key.isEmpty) return;
  if (type == 'header') {
    req.headers.set(header, prefix.isEmpty ? key : '$prefix$key');
  } else {
    req.headers.set('Authorization', prefix.isEmpty ? key : '$prefix$key');
  }
}

String _inferProtocol(ProviderSpec spec) {
  final tts = spec.raw['tts'];
  if (tts is Map && '${tts['protocol'] ?? ''}'.isNotEmpty) return '${tts['protocol']}';
  if (spec.protocol == 'mimo') return 'mimo-chat';
  return 'openai-speech';
}

String _defaultModel(ProviderSpec spec) {
  final declared = '${spec.raw['tts_default_model'] ?? ''}'.trim();
  if (declared.isNotEmpty) return declared;
  for (final m in spec.models) {
    if (m.caps.contains('tts')) return m.id;
  }
  return spec.models.isEmpty ? '' : spec.models.first.id;
}

String _defaultMimoModel(ProviderSpec spec) {
  final tts = spec.raw['tts'];
  if (tts is Map) {
    final models = (tts['models'] as List?) ?? const [];
    if (models.isNotEmpty && models.first is Map) {
      return '${(models.first as Map)['id'] ?? 'mimo-v2.5-tts'}';
    }
  }
  return 'mimo-v2.5-tts';
}

Future<List<int>> _readBytes(HttpClientResponse res) async {
  final bytes = <int>[];
  await for (final chunk in res) {
    bytes.addAll(chunk);
  }
  return bytes;
}

String _trimSlash(String s) {
  var t = s.trim();
  while (t.endsWith('/')) {
    t = t.substring(0, t.length - 1);
  }
  return t;
}

String _briefError(List<int> bytes, int status) {
  var text = '';
  try {
    text = utf8.decode(bytes, allowMalformed: true);
  } catch (_) {}
  final t = text.trim();
  if (t.isEmpty) return 'HTTP $status';
  return 'HTTP $status：${t.length > 300 ? t.substring(0, 300) : t}';
}
