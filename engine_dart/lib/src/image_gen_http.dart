/// 生图的 HTTP 一层：发请求、下载、把上游错误翻成人话。
///
/// 单独拆出来的原因不是"文件太长"，而是**错误映射**是最容易改错、也最需要
/// 单独测的一段：方舟的 401 有「key 与 base_url 不配套」和「key 无效」两种，
/// 400 里有内容审核，404 里有模型不在套餐。混在业务代码里没人敢动。
library;

import 'dart:convert';
import 'dart:io';

class ImageGenError implements Exception {
  ImageGenError(this.code, this.message, {this.status = 0, this.hint = ''});

  /// no_provider / no_key / no_model / unsupported / upstream / timeout / empty / download
  final String code;
  final String message;
  final int status;

  /// 给人看的下一步动作。生图失败九成是配置问题，只回一句 HTTP 401 没有信息量。
  final String hint;

  @override
  String toString() => message;

  Map<String, Object?> toJson() =>
      {'code': code, 'message': message, 'status': status, 'hint': hint};
}

/// `POST {base}/images/generations`。
///
/// 自己管 client 生命周期：调用方只需要给 base/key/body。
/// 以前让调用方持有 client，结果出现「finally 里 close 了、后又拿它下载」的日志 ——
/// 这类错误不该有机会写出来。
Future<Map<String, Object?>> postImages({
  required String url,
  required String key,
  required Map<String, Object?> body,
  Duration timeout = const Duration(seconds: 240),
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final req = await client.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
    if (key.isNotEmpty) {
      req.headers.set('Authorization', 'Bearer $key');
      // 方舟认 Bearer 就够；这里不额外塞 X-Product，那是宿主 REST 的口味。
    }
    req.add(utf8.encode(jsonEncode(body)));
    final res = await req.close().timeout(timeout);
    final raw = await res.transform(utf8.decoder).join().timeout(timeout);
    if (res.statusCode == 200) {
      final j = jsonDecode(raw);
      if (j is Map) return j.map((k, v) => MapEntry('$k', v));
      throw ImageGenError('upstream', '返回不是 JSON 对象');
    }
    throw _error(res.statusCode, raw, url);
  } on SocketException catch (e) {
    throw ImageGenError('upstream', '连不上上游：${e.message}');
  } finally {
    client.close(force: true);
  }
}

/// 把 url 或 b64_json 变成字节。
Future<List<int>> fetchImage(String url, {String b64 = '',
    Duration timeout = const Duration(seconds: 240)}) async {
  if (b64.isNotEmpty) return base64Decode(b64);
  if (url.isEmpty) throw ImageGenError('download', '返回里既没有 url 也没有 b64_json');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final req = await client.getUrl(Uri.parse(url));
    final res = await req.close().timeout(timeout);
    if (res.statusCode != 200) {
      throw ImageGenError('download', '下载生成结果失败：HTTP ${res.statusCode}');
    }
    final chunks = <int>[];
    await for (final c in res) {
      chunks.addAll(c);
    }
    if (chunks.isEmpty) throw ImageGenError('download', '下载到的图是空的');
    return chunks;
  } on SocketException catch (e) {
    throw ImageGenError('download', '下载失败：${e.message}');
  } finally {
    client.close(force: true);
  }
}

ImageGenError _error(int status, String raw, String url) {
  var code = '';
  var msg = raw;
  try {
    final j = jsonDecode(raw);
    if (j is Map) {
      final e = (j['error'] as Map?) ?? j;
      code = '${e['code'] ?? ''}';
      msg = '${e['message'] ?? raw}';
    }
  } catch (_) {
    // 非 JSON 的上游错误（网关 HTML、nginx 502）就原样带回
  }

  if (status == 401 || status == 403) {
    final isPlan = url.contains('/api/plan/');
    return ImageGenError('upstream', '鉴权失败：$msg', status: status,
        hint: isPlan
            ? 'Agent Plan 专用 key 只能打 /api/plan/v3；后付费 key 请把厂商 base_url 改成 https://ark.cn-beijing.volces.com/api/v3'
            : '后付费 key 打的是 /api/v3；Agent Plan 套餐请把 base_url 改成 https://ark.cn-beijing.volces.com/api/plan/v3');
  }
  if (code == 'UnsupportedModel' || status == 404) {
    return ImageGenError('no_model', '模型不被这个套餐支持：$msg', status: status,
        hint: 'Agent Plan 目前只有 doubao-seedream-5-0-pro 与 doubao-seedream-5.0-flash');
  }
  if (raw.contains('SensitiveContent')) {
    return ImageGenError('upstream', '内容审核未通过：$msg', status: status,
        hint: '换掉提示词里的人物/暴力描述，或改用更含蓄的写法');
  }
  if (status == 429) {
    return ImageGenError('upstream', '额度或并发排队超限：$msg', status: status,
        hint: '等一会儿再试；同一时间只发一张');
  }
  return ImageGenError('upstream', 'HTTP $status：$msg', status: status);
}
