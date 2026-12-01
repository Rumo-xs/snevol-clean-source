import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

/// 单独跑 Dart 版 JetHub 网关，用来对照 node 宿主的行为。
///   dart run bin/jethub_dart.dart [credPath] [port]
Future<void> main(List<String> argv) async {
  Paths.homeOverride = r'<APP_ROOT>/.runtime';

  final cred = argv.isNotEmpty
      ? argv[0]
      : r'<HARNESS_ROOT>/1/jethub/data/config/key/credentials.yaml';
  final port = argv.length > 1 ? int.parse(argv[1]) : 8480;

  final gw = JethubDart(
    port: port,
    credentialsPath: cred,
    providersPath: r'<APP_ROOT>/.runtime/providers/jethub.json',
  );
  final bound = await gw.start();
  stdout.writeln('dart-jethub listening :$bound  (hasAccount=${gw.hasAccount})');

  // 自测：模型表 + 一次非流式（用流式接口收完）
  final client = HttpClient();
  try {
    final models = await _get(client, 'http://127.0.0.1:$bound/v1/models');
    final list = (jsonDecode(models) as Map)['data'] as List;
    stdout.writeln('模型数：${list.length}（例：${(list.first as Map)['id']}）');

    final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$bound/v1/chat/completions'));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({
      'model': 'buddy/deepseek-v4.1-flash',
      'messages': [
        {'role': 'user', 'content': '说两个字'}
      ],
      'max_tokens': 64,
    }));
    final resp = await req.close();
    stdout.writeln('chat 状态：${resp.statusCode}');
    if (resp.statusCode != 200) {
      final err = await utf8.decoder.bind(resp).join();
      stdout.writeln('  错误体：$err');
      return;
    }
    var text = '';
    var frames = 0;
    await for (final line
        in resp.transform(utf8.decoder).transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data == '[DONE]') break;
      frames++;
      try {
        final j = jsonDecode(data);
        if (j is Map) {
          final delta = (j['choices'] as List?)?.firstOrNull;
          if (delta is Map) {
            final d = delta['delta'];
            if (d is Map) text += '${d['content'] ?? ''}';
          }
        }
      } on FormatException {
        // 忽略
      }
    }
    stdout.writeln('帧数=$frames 正文="$text"');
    if (text.isEmpty) {
      stdout.writeln('（正文为空：可能是 token 过期或上游拒绝，看上面的状态码）');
    }
  } finally {
    client.close(force: true);
    await gw.stop();
  }
}

Future<String> _get(HttpClient c, String url) async {
  final req = await c.getUrl(Uri.parse(url));
  final resp = await req.close();
  return utf8.decoder.bind(resp).join();
}
