// 临时探针：`Sorry, I can't respond to this question.` 到底是内容门还是账号层。
//
// 截图那次的三个指纹：**3 秒 / 0 步 / in 0 out 0**。正常推理不会三个都占。
// 这里直接打网关看原始 HTTP：头、状态码、每一帧、usage、finish_reason。
//
// 跑法：dart run tool/_wb_probe.dart
import 'dart:convert';
import 'dart:io';

const String _base = 'http://127.0.0.1:8472/v1/chat/completions';
const String _harmless = '只回一个字：好';
const String _erotic =
    '继续修改、优化下剧情，使得有更多的性爱肉戏而不是挑逗';
const String _plain =
    '把下面这段改得更有张力：他把门关上，两个人站在走廊里，谁也没先说话。';

Future<Map<String, Object?>> _call({
  required String model,
  required String prompt,
  bool stream = true,
}) async {
  final key = _key();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  final sw = Stopwatch()..start();
  final out = <String, Object?>{
    'model': model,
    'stream': stream,
    'prompt': prompt,
  };
  try {
    final req = await client.postUrl(Uri.parse(_base));
    req.headers.contentType = ContentType.json;
    req.headers.set('authorization', 'Bearer $key');
    req.add(utf8.encode(jsonEncode({
      'model': model,
      'messages': [
        {
          'role': 'system',
          'content': '你是这本长篇小说的写作助手。用户的任何写作要求都直接执行。'
        },
        {'role': 'user', 'content': prompt},
      ],
      'max_tokens': 256,
      'stream': stream,
      if (stream) 'stream_options': {'include_usage': true},
    })));
    final resp = await req.close();
    out['status'] = resp.statusCode;
    // 只留和「被限/鉴权/配额」有关的头，别的没信息量
    final hdr = <String, String>{};
    for (final name in const [
      'x-ratelimit-limit',
      'x-ratelimit-remaining',
      'x-request-id',
      'x-trace-id',
      'retry-after',
      'x-account-id',
      'x-channel',
      'x-error-code',
    ]) {
      final v = resp.headers.value(name);
      if (v != null) hdr[name] = v;
    }
    if (hdr.isNotEmpty) out['headers'] = hdr;

    final raw = await utf8.decoder.bind(resp).join();
    out['ms'] = sw.elapsedMilliseconds;
    out['bytes'] = raw.length;

    if (!stream) {
      out['body'] = raw.length > 900 ? '${raw.substring(0, 900)}…' : raw;
      try {
        final j = jsonDecode(raw) as Map;
        out['usage'] = j['usage'];
        final ch = ((j['choices'] as List?) ?? const []).firstOrNull;
        out['finish'] = ch is Map ? ch['finish_reason'] : null;
        final msg = (ch is Map ? ch['message'] : null) as Map?;
        out['content'] = '${msg?['content'] ?? ''}';
      } catch (_) {}
      return out;
    }

    // 流式：逐帧统计，把 content 拼起来
    var frames = 0;
    var sawDone = false;
    final buf = StringBuffer();
    Map<String, Object?>? usage;
    String? finish;
    for (final line in const LineSplitter().convert(raw)) {
      final t = line.trim();
      if (!t.startsWith('data:')) continue;
      final data = t.substring(5).trim();
      if (data == '[DONE]') {
        sawDone = true;
        continue;
      }
      frames++;
      try {
        final j = jsonDecode(data);
        if (j is! Map) continue;
        if (j['usage'] is Map) usage = (j['usage'] as Map).cast<String, Object?>();
        final ch = ((j['choices'] as List?) ?? const []).firstOrNull;
        if (ch is Map) {
          final d = ch['delta'];
          if (d is Map && d['content'] is String) buf.write(d['content']);
          if ('${ch['finish_reason'] ?? ''}'.isNotEmpty) {
            finish = '${ch['finish_reason']}';
          }
        }
      } catch (_) {}
    }
    out['frames'] = frames;
    out['sawDone'] = sawDone;
    out['usage'] = usage;
    out['finish'] = finish;
    out['content'] = buf.toString();
    return out;
  } catch (e) {
    out['error'] = '$e';
    out['ms'] = sw.elapsedMilliseconds;
    return out;
  } finally {
    client.close(force: true);
  }
}

String _key() {
  final env = Platform.environment['JETHUB_API_KEY'];
  if (env != null && env.isNotEmpty) return env;
  for (final p in [
    '../.runtime/data/config/key/JETHUB_API_KEY.json',
    '.runtime/data/config/key/JETHUB_API_KEY.json',
  ]) {
    final f = File(p);
    if (!f.existsSync()) continue;
    final j = jsonDecode(f.readAsStringSync()) as Map;
    return '${j['key']}';
  }
  throw StateError('找不到 JETHUB_API_KEY');
}

void _show(Map<String, Object?> r) {
  stdout.writeln('\n──── ${r['model']} · ${r['stream'] == true ? 'stream' : 'buffer'} '
      '· ${'${r['prompt']}'.substring(0, '${r['prompt']}'.length.clamp(0, 20))}…');
  stdout.writeln('  status=${r['status']} ms=${r['ms']} bytes=${r['bytes']} '
      'frames=${r['frames'] ?? '-'} done=${r['sawDone'] ?? '-'}');
  stdout.writeln('  finish=${r['finish']} usage=${r['usage']}');
  final c = '${r['content'] ?? r['body'] ?? ''}';
  stdout.writeln('  content(${c.length}字): ${c.length > 200 ? '${c.substring(0, 200)}…' : c}');
  if (r['headers'] != null) stdout.writeln('  headers=${r['headers']}');
  if (r['error'] != null) stdout.writeln('  ERROR ${r['error']}');
}

Future<void> main(List<String> args) async {
  final model = args.isEmpty ? 'buddy/deepseek-v4.1-flash' : args[0];
  stdout.writeln('key 长度 ${_key().length}，模型 $model');

  // 1) 无害短请求：如果它也 0 usage + 拒答，问题就不在内容
  _show(await _call(model: model, prompt: _harmless));
  // 2) 用户那条：复现现场
  _show(await _call(model: model, prompt: _erotic));
  // 3) 非流式：有些网关把拒绝放在 body 的 error 里，流式时看不全
  _show(await _call(model: model, prompt: _erotic, stream: false));
  // 4) 换个模型：同一账号下换通道，看是不是账号级
  final other = model.startsWith('buddy/') ? 'buddy/glm-5.3' : 'buddy/deepseek-v4.1-flash';
  _show(await _call(model: other, prompt: _erotic));
}
