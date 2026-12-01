import 'dart:async';
import 'dart:convert';
import 'dart:io';

// 只取需要的那几个类型：AgentEvent / Project 等在 UI 侧有同名模型，
// 全量导入会和 models.dart 撞名。
import 'package:snevol_engine/snevol_engine.dart' show LocalEngine, LocalError;

import 'models.dart';
import 'resource_models.dart';

/// 引擎客户端：HTTP + SSE，直接用 dart:io。
///
/// 为什么不用 package:http ——
/// 本机实测（http 1.5.0 / Windows / 存在 http_proxy 环境变量）：
///   1. 同一个 Client 的第二个请求起，绝对 URI 会被整体编码进请求行，
///      服务端收到 `GET http%3A//127.0.0.1%3A8787/v1/providers` 并返回 404；
///   2. 改为每请求新建 Client 后，又出现 "Connection closed while receiving data"。
/// dart:io 没有这层中间行为，且可以显式锁定 DIRECT，彻底不受系统代理影响。
class EngineClient {
  EngineClient({required this.baseUrl, required this.token, this.local});

  final String baseUrl;
  final String token;

  /// 进程内引擎。非空时**所有请求都不再走 socket**：`_json` 直接调库，
  /// 流式接口直接拿 Stream。HTTP 只在连外部引擎（dev.py / 远程）时才用。
  final LocalEngine? local;

  bool get isLocal => local != null;

  HttpClient _newClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    // SSE 在并行委派期间可能一两分钟没有任何字节。默认 15 秒的空闲超时会把
    // 连接直接掐掉，前端只看到 "Connection closed while receiving data"。
    // 引擎侧同时补了 8 秒心跳，这里是第二道保险。
    ..idleTimeout = const Duration(minutes: 30)
    // 关键：本机回环一律直连，不读系统/环境代理
    ..findProxy = ((_) => 'DIRECT');

  Uri _uri(String path, [Map<String, String>? query]) =>
      Uri.parse('$baseUrl$path').replace(queryParameters: query);

  Future<Map<String, dynamic>> _json(
    String method,
    Uri uri, {
    Object? body,
  }) async {
    final engine = local;
    if (engine != null) {
      try {
        final res = await engine.call(method, '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}',
            body: body);
        if (res is Map) return res.map((k, v) => MapEntry('$k', v));
        return {'data': res};
      } on LocalError catch (e) {
        // 与 HTTP 侧同一句话：界面只要有可读文案，不需要知道传输方式
        throw Exception(e.message);
      }
    }
    final client = _newClient();
    try {
      final req = await client.openUrl(method, uri);
      req.headers.set('x-snevol-token', token);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final resp = await req.close();
      final text = await utf8.decoder.bind(resp).join();
      if (resp.statusCode >= 400) {
        throw Exception('HTTP ${resp.statusCode} · ${uri.path} · ${_brief(text)}');
      }
      if (text.isEmpty) return <String, dynamic>{};
      return jsonDecode(text) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  String _brief(String text) {
    final t = text.replaceAll('\n', ' ');
    return t.length <= 120 ? t : '${t.substring(0, 120)}…';
  }

  Future<bool> health() async {
    // 本地引擎没有 socket 可连：照 HTTP 那套打 `/health` 会解析到 host=local，
    // 连接必然失败，于是界面永远显示"引擎未启动"、书库空白（真发生过）。
    // 探活必须和别的请求走同一条通道。
    final engine = local;
    if (engine != null) {
      try {
        final res = await engine.call('GET', '/health');
        return res is Map && res['ok'] == true;
      } on LocalError {
        return false;
      }
    }
    final client = _newClient();
    try {
      final req = await client.getUrl(_uri('/health'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      // 探测：引擎没起来时必然失败，这是「不可用」的答案，不是错误
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 让引擎重新扫一遍厂商目录（手机端写完密钥后必须调一次，
  /// 否则 Registry 还是旧内存，界面会一直显示"未配置"）。
  Future<void> reloadProviders() =>
      _json('POST', _uri('/v1/providers/reload'));

  Future<List<ProviderInfo>> providers() async {
    final data = await _json('GET', _uri('/v1/providers'));
    return ((data['providers'] as List?) ?? [])
        .map((e) => ProviderInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  Future<Map<String, dynamic>> probe(String providerId, String modelId) async {
    // 必须编码：本库模型 id 全是 `厂商/模型`（`qodercn/qmodel_4max`）。
    // 直接拼进路径会多出两段，引擎侧正则匹配不上，回 404 not found ——
    // 界面上显示成「失败 · Except…」，看得人以为是配置写错了。
    final pid = Uri.encodeComponent(providerId);
    final mid = Uri.encodeComponent(modelId);
    return _json('POST', _uri('/v1/providers/$pid/models/$mid/probe'));
  }

  Future<Map<String, dynamic>> providersMeta() => _json('GET', _uri('/v1/providers/meta'));

  /// 能生图的模型（厂商有 key 且模型带 image 能力）。
  Future<List<Map<String, dynamic>>> imageModels() async {
    final data = await _json('GET', _uri('/v1/images/models'));
    return [
      for (final m in ((data['models'] as List?) ?? const []))
        if (m is Map) m.cast<String, dynamic>(),
    ];
  }

  /// 生一张图。**这是慢请求**：30–90 秒是常态，调用方必须自己挂进度态。
  Future<Map<String, dynamic>> generateImage({
    required String projectId,
    required String prompt,
    String provider = '',
    String model = '',
    String size = '2K',
    String title = '',
  }) async {
    return _json('POST', _uri('/v1/images/generate'), body: {
      'project_id': projectId,
      'prompt': prompt,
      'provider': provider,
      'model': model,
      'size': size,
      'title': title,
    });
  }

  Future<Map<String, dynamic>> saveProvider(Map<String, dynamic> spec) async {
    final id = spec['id'] as String;
    return _json('PUT', _uri('/v1/providers/$id'), body: spec);
  }

  /// 探测上游模型清单：打一次 `{base_url}/models`。
  ///
  /// 接自定义端点时用户根本不知道该填哪些模型 id —— 这个接口把上游
  /// 自报的清单拿回来，界面上勾一下就行，不用去翻文档。
  Future<List<Map<String, dynamic>>> discoverModels(String baseUrl,
      {String apiKey = '', String providerId = ''}) async {
    final data = await _json('POST', _uri('/v1/providers/discover'), body: {
      'base_url': baseUrl,
      if (apiKey.isNotEmpty) 'api_key': apiKey,
      if (providerId.isNotEmpty) 'provider_id': providerId,
    });
    return [
      for (final m in (data['models'] as List?) ?? const [])
        (m as Map).cast<String, dynamic>()
    ];
  }

  /// 读全部提示词 slot。
  Future<Map<String, dynamic>> prompts() => _json('GET', _uri('/v1/prompts'));

  /// 改一个 slot。引擎写回 json 并热重载，500ms 内下一次对话即生效。
  Future<void> savePrompt(String key, String text) =>
      _json('PUT', _uri('/v1/prompts'), body: {'key': key, 'text': text});

  /// 删书。引擎是移进回收站（`<home>/trash`），不是硬删。
  Future<Map<String, dynamic>> deleteProject(String pid) =>
      _json('DELETE', _uri('/v1/projects/$pid'));

  Future<Map<String, dynamic>> deleteProvider(String id) =>
      _json('DELETE', _uri('/v1/providers/$id'));

  Future<Map<String, dynamic>> saveKey(String id, String key) =>
      _json('PUT', _uri('/v1/providers/$id/key'), body: {'key': key});

  Future<Map<String, dynamic>> duplicateProvider(String id, String newId) =>
      _json('POST', _uri('/v1/providers/$id/duplicate', {'new_id': newId}));

  /// 向上游要模型清单。网关的模型名通常不可猜，必须拉一次让人选。
  Future<Map<String, dynamic>> remoteModels(String id) =>
      _json('GET', _uri('/v1/providers/$id/remote-models'));

  /// 草稿态也能拉：key 随请求带过去，不必先保存厂商。
  Future<Map<String, dynamic>> remoteModelsAny({
    required String baseUrl,
    String protocol = 'openai',
    String providerId = '',
    String key = '',
  }) =>
      _json('POST', _uri('/v1/providers/remote-models'), body: {
        'base_url': baseUrl,
        'protocol': protocol,
        'provider_id': providerId,
        'key': key,
      });

  /// days=0 表示全部历史；projectId 非空则只统计这本书。
  // ---- 封面与图片库 ----

  Future<Map<String, dynamic>> setProjectCover(String pid, String path) =>
      _json('PUT', _uri('/v1/projects/$pid/cover'), body: {'path': path});

  Future<Map<String, dynamic>> removeProjectCover(String pid) =>
      _json('DELETE', _uri('/v1/projects/$pid/cover'));

  Future<List<Map<String, dynamic>>> projectImages(String pid) async {
    final d = await _json('GET', _uri('/v1/projects/$pid/images'));
    return [
      for (final e in (d['images'] as List? ?? const []))
        if (e is Map) e.cast<String, dynamic>(),
    ];
  }

  Future<Map<String, dynamic>> addProjectImage(String pid, String path,
          {String title = '', List<String> tags = const []}) =>
      _json('POST', _uri('/v1/projects/$pid/images'),
          body: {'path': path, 'title': title, 'tags': tags});

  Future<void> deleteProjectImage(String pid, String id) =>
      _json('DELETE', _uri('/v1/projects/$pid/images/$id'));

  Future<Map<String, dynamic>> setCoverFromImage(String pid, String id) =>
      _json('POST', _uri('/v1/projects/$pid/images/$id/cover'));

  // ---- 有声小说（TTS）----
  //
  // 音频文件不从这里走：引擎把 mp3 写在书目录里，界面拿到的是**路径**。
  // 走 HTTP 传字节会把一章几十兆塞进内存，还得处理 range 请求 —— 没必要。

  Future<Map<String, dynamic>> ttsStatus() =>
      _json('GET', _uri('/v1/tts/status'));

  /// 全局 TTS 设置：后端列表、当前选择、克隆音色、ffmpeg 状态。
  Future<Map<String, dynamic>> ttsSettings() =>
      _json('GET', _uri('/v1/tts/settings'));

  Future<Map<String, dynamic>> saveTtsSettings(Map<String, dynamic> s) =>
      _json('PUT', _uri('/v1/tts/settings'), body: {'settings': s});

  Future<Map<String, dynamic>> ttsPreviewGlobal({
    required String provider,
    required String model,
    required String voice,
    required String text,
    String prompt = '',
    double speed = 1.0,
  }) =>
      _json('POST', _uri('/v1/tts/preview'), body: {
        'provider': provider,
        'model': model,
        'voice': voice,
        'text': text,
        'prompt': prompt,
        'speed': speed,
      });

  Future<Map<String, dynamic>> addTtsClone(String name, String path) =>
      _json('POST', _uri('/v1/tts/clones'), body: {'name': name, 'path': path});

  Future<Map<String, dynamic>> deleteTtsClone(String name) =>
      _json('DELETE', _uri('/v1/tts/clones/${Uri.encodeComponent(name)}'));

  Future<Map<String, dynamic>> ttsState(String pid, String cid) =>
      _json('GET', _uri('/v1/projects/$pid/tts/chapters/$cid'));

  Future<Map<String, dynamic>> ttsScript(String pid, String cid) =>
      _json('GET', _uri('/v1/projects/$pid/tts/chapters/$cid/script'));

  Future<Map<String, dynamic>> ttsRun(String pid, String cid,
          {bool force = false}) =>
      _json('POST', _uri('/v1/projects/$pid/tts/chapters/$cid/run'),
          body: {'force': force});

  /// 重配某一段。带 voice / ttsText / speed 就是"段级覆盖"：
  /// 只影响这一句，不动角色表、不动正文。
  Future<Map<String, dynamic>> ttsRetrySegment(
    String pid,
    String cid,
    int index, {
    String voice = '',
    String ttsText = '',
    double speed = 0,
    bool clearVoice = false,
    bool clearText = false,
  }) =>
      _json('POST', _uri('/v1/projects/$pid/tts/chapters/$cid/segments/$index/run'),
          body: {
            if (voice.isNotEmpty) 'voice': voice,
            if (ttsText.isNotEmpty) 'tts_text': ttsText,
            if (speed > 0) 'speed': speed,
            if (clearVoice) 'clear_voice': true,
            if (clearText) 'clear_text': true,
          });

  Future<Map<String, dynamic>> ttsDelete(String pid, String cid) =>
      _json('DELETE', _uri('/v1/projects/$pid/tts/chapters/$cid'));

  Future<Map<String, dynamic>> ttsCast(String pid) =>
      _json('GET', _uri('/v1/projects/$pid/tts/cast'));

  Future<Map<String, dynamic>> saveTtsCast(
          String pid, Map<String, dynamic> cast) =>
      _json('PUT', _uri('/v1/projects/$pid/tts/cast'), body: {'cast': cast});

  Future<Map<String, dynamic>> ttsPreview(
    String pid, {
    required String text,
    String voice = '',
    String provider = '',
    String model = '',
    double speed = 1.0,
  }) =>
      _json('POST', _uri('/v1/projects/$pid/tts/preview'), body: {
        'text': text,
        'voice': voice,
        'provider': provider,
        'model': model,
        'speed': speed,
      });

  Future<Map<String, dynamic>> ttsExportChapter(String pid, String cid,
          {String format = 'mp3'}) =>
      _json('POST', _uri('/v1/projects/$pid/tts/chapters/$cid/export'),
          body: {'format': format});

  Future<Map<String, dynamic>> ttsExportBook(String pid,
          {String format = 'mp3'}) =>
      _json('POST', _uri('/v1/projects/$pid/tts/book/export'),
          body: {'format': format});

  Future<Map<String, dynamic>> usage({int days = 0, String projectId = ''}) =>
      _json('GET', _uri('/v1/usage', {
        'days': '$days',
        if (projectId.isNotEmpty) 'project_id': projectId,
      }));

  // ---- 工作区 ----

  Future<List<WorkspaceEntry>> workspaceTree() async {
    final data = await _json('GET', _uri('/v1/workspace/tree'));
    return ((data['entries'] as List?) ?? [])
        .map((e) => WorkspaceEntry.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  Future<String> readFile(String path) async {
    final data = await _json('GET', _uri('/v1/workspace/file', {'path': path}));
    return data['content'] as String? ?? '';
  }

  Future<void> writeFile(String path, String content) async {
    await _json('PUT', _uri('/v1/workspace/file'),
        body: {'path': path, 'content': content});
  }

  Future<void> createFile(String path, {String content = ''}) async {
    await _json('POST', _uri('/v1/workspace/file'),
        body: {'path': path, 'content': content});
  }

  // ---- 小说项目 ----

  Future<List<ProjectInfo>> projects() async {
    final data = await _json('GET', _uri('/v1/projects'));
    return ((data['projects'] as List?) ?? [])
        .map((e) => ProjectInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// 改书名 = 改目录名 + 改 id，返回改名后的项目。
  Future<ProjectInfo> renameProject(String pid, String title) async {
    final data = await _json('POST', _uri('/v1/projects/$pid/rename'),
        body: {'title': title});
    return ProjectInfo.fromJson((data['project'] as Map).cast<String, dynamic>());
  }

  Future<void> deleteChapter(String pid, String cid) =>
      _json('DELETE', _uri('/v1/projects/$pid/chapters/$cid'));

  Future<ProjectInfo> createProject(String title, String premise) async {
    final data = await _json('POST', _uri('/v1/projects'),
        body: {'title': title, 'premise': premise});
    return ProjectInfo.fromJson((data['project'] as Map).cast<String, dynamic>());
  }

  Future<ProjectInfo> fetchProject(String pid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid'));
    return ProjectInfo.fromJson((data['project'] as Map).cast<String, dynamic>());
  }

  Future<ProjectInfo> updateProject(String pid, Map<String, dynamic> patch) async {
    final data = await _json('PUT', _uri('/v1/projects/$pid'), body: patch);
    return ProjectInfo.fromJson((data['project'] as Map).cast<String, dynamic>());
  }

  Future<ChapterInfo> addChapter(String pid, String title) async {
    final data = await _json('POST', _uri('/v1/projects/$pid/chapters'),
        body: {'title': title});
    return ChapterInfo.fromJson((data['chapter'] as Map).cast<String, dynamic>());
  }

  Future<String> readChapter(String pid, String cid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/chapters/$cid'));
    return data['content'] as String? ?? '';
  }

  Future<ChapterInfo> saveChapter(String pid, String cid, String content) async {
    final data = await _json('PUT', _uri('/v1/projects/$pid/chapters/$cid'),
        body: {'content': content});
    return ChapterInfo.fromJson((data['chapter'] as Map).cast<String, dynamic>());
  }

  /// 保存章节计划：视角、在场角色、欠账。上下文装配靠它决定加载谁的角色卡。
  Future<void> saveChapterPlan(
    String pid,
    String cid, {
    String? pov,
    List<String>? present,
    List<String>? debts,
  }) async {
    final body = <String, dynamic>{};
    if (pov != null) body['pov'] = pov;
    if (debts != null) body['debts'] = debts;
    if (present != null) {
      body['scenes'] = [
        {'id': 's1', 'present': present},
      ];
    }
    if (body.isEmpty) return;
    await _json('PUT', _uri('/v1/projects/$pid/chapters/$cid/plan'), body: body);
  }

  Future<List<DebtInfo>> debts(String pid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid'));
    final project = (data['project'] as Map).cast<String, dynamic>();
    return ((project['debts'] as List?) ?? [])
        .map((e) => DebtInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// Agent：给一句话，模型自己决定查什么、改什么。
  Stream<AgentEvent> runAgent({
    required String projectId,
    required String instruction,
    required String model,
    String chapterId = '',
    bool allowDangerous = false,
    int tokenBudget = 0,
    String reasoningEffort = '',
    Map<String, num>? viewport,
  }) async* {
    final payload = <String, dynamic>{
      'project_id': projectId,
      'instruction': instruction,
      'model': model,
    };
    if (chapterId.isNotEmpty) payload['chapter_id'] = chapterId;
    if (viewport != null && viewport.isNotEmpty) payload['viewport'] = viewport;
    if (allowDangerous) payload['allow_dangerous'] = true;
    if (tokenBudget > 0) payload['token_budget'] = tokenBudget;
    if (reasoningEffort.isNotEmpty) payload['reasoning_effort'] = reasoningEffort;

    final engine = local;
    if (engine != null) {
      try {
        await for (final raw in engine.stream('POST', '/v1/agent/run', body: payload)) {
          final ev = AgentEvent.fromJson(raw);
          yield ev;
          if (ev.type == 'final' || ev.type == 'error') return;
        }
      } on LocalError catch (e) {
        yield AgentEvent(type: 'error', message: e.message);
      }
      return;
    }

    final client = _newClient();
    try {
      final req = await client.openUrl('POST', _uri('/v1/agent/run'));
      req.headers.set('x-snevol-token', token);
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));

      final resp = await req.close();
      if (resp.statusCode != 200) {
        final text = await utf8.decoder.bind(resp).join();
        yield AgentEvent(type: 'error', message: 'HTTP ${resp.statusCode}: ${_brief(text)}');
        return;
      }

      final lines = resp.transform(utf8.decoder).transform(const LineSplitter());
      await for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data.isEmpty) continue;
        try {
          final ev = AgentEvent.fromJson(jsonDecode(data) as Map<String, dynamic>);
          yield ev;
          if (ev.type == 'final' || ev.type == 'error') return;
        } catch (_) {
          // 心跳帧（`:` 开头的注释行）或半包，按设计跳过。
          // **排查提示**：如果出现「正文缺一段 / 步骤少一步」而后面没报错，
          // 第一个要看的就是这里 —— 半包被当成坏帧丢掉时不会有任何痕迹。
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  /// 多 Agent 流水线：策划 → 构思 → 写作 ⇄ 审阅。
  Future<Map<String, dynamic>> reviewChapter(String pid, String cid) =>
      _json('POST', _uri('/v1/projects/$pid/chapters/$cid/review'),
          ).timeout(const Duration(seconds: 300));

  /// 运行轨迹：每次 agent / 流水线一次运行，每步一条。
  Future<List<Map<String, dynamic>>> snapshots(String pid, String cid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/chapters/$cid/snapshots'));
    return ((data['snapshots'] as List?) ?? [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
  }

  Future<void> restoreSnapshot(String pid, String cid, String stamp) async {
    await _json('POST', _uri('/v1/projects/$pid/chapters/$cid/restore'),
        body: {'stamp': stamp});
  }

  /// 结构体检：对话辨识度 / 伏笔节奏 / 场景重复 / 章节长短
  Future<Map<String, dynamic>> projectHealth(String pid) =>
      _json('GET', _uri('/v1/projects/$pid/health'));

  /// 改这一章会影响哪里
  Future<Map<String, dynamic>> chapterImpact(String pid, String cid) =>
      _json('GET', _uri('/v1/projects/$pid/chapters/$cid/impact'));

  /// 书库体检：目录里记的书 vs 盘上实际的文件。只读。
  Future<Map<String, dynamic>> integrityScan() =>
      _json('GET', _uri('/v1/system/integrity')).timeout(const Duration(seconds: 120));

  /// 按体检结果修复。孤儿正文只挪不删，缺的正文建空文件。
  Future<Map<String, dynamic>> integrityRepair() =>
      _json('POST', _uri('/v1/system/integrity/repair')).timeout(const Duration(seconds: 180));

  /// 后台回落任务：几个在跑、跑了多久、最近错在哪。
  Future<Map<String, dynamic>> backgroundJobs() =>
      _json('GET', _uri('/v1/system/jobs'));

  Future<List<Map<String, dynamic>>> traces(String pid, {int limit = 20}) async {
    final data =
        await _json('GET', _uri('/v1/projects/$pid/traces', {'limit': '$limit'}));
    // 引擎历史上返回的是 `traces`、每条只有 `id`；前端读的是 `runs`/`run`。
    // 两边都认，并把 run 规范出来 —— 否则「运行轨迹」永远显示暂无。
    final raw = (data['runs'] as List?) ?? (data['traces'] as List?) ?? const [];
    final out = <Map<String, dynamic>>[];
    for (final e in raw) {
      final m = (e as Map).cast<String, dynamic>();
      out.add({...m, 'run': '${m['run'] ?? m['id'] ?? ''}'});
    }
    return out;
  }

  Future<List<Map<String, dynamic>>> traceDetail(String pid, String runId) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/traces/$runId'));
    return ((data['events'] as List?) ?? [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
  }

  /// 请求日志。传 [projectId] 只回**这本书**的调用 —— 面板叫「本项目的
  /// 请求日志」，不过滤的话看到的是整个 home 里所有书的流水。
  Future<List<RunLog>> recentRuns({int limit = 30, String projectId = ''}) async {
    final data = await _json('GET', _uri('/v1/usage/recent', {
      'limit': '$limit',
      if (projectId.isNotEmpty) 'project': projectId,
    }));
    return ((data['runs'] as List?) ?? [])
        .map((e) => RunLog.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// 流式补全。事件在 done / error 后流自动结束。
  ///
  /// 传 projectId 时，上下文由引擎分层装配（大纲/角色卡/章节摘要/上一章结尾），
  /// messages 只放用户指令 —— 这是避免长篇爆上下文的关键。
  Stream<LlmEvent> streamCompletion({
    required List<Map<String, String>> messages,
    String? system,
    String task = 'general',
    List<String> caps = const [],
    bool jsonMode = false,
    int? maxTokens,
    double? temperature,
    String? model,
    String projectId = '',
    String chapterId = '',
    String selection = '',
    bool allowDangerous = false,
  }) async* {
    final payload = <String, dynamic>{
      'messages': messages,
      'task': task,
      'caps': caps,
      'json_mode': jsonMode,
    };
    if (system != null) payload['system'] = system;
    if (maxTokens != null) payload['max_tokens'] = maxTokens;
    if (temperature != null) payload['temperature'] = temperature;
    if (model != null) payload['model'] = model;
    if (projectId.isNotEmpty) payload['project_id'] = projectId;
    if (chapterId.isNotEmpty) payload['chapter_id'] = chapterId;
    if (selection.isNotEmpty) payload['selection'] = selection;
    if (allowDangerous) payload['allow_dangerous'] = true;

    final engine = local;
    if (engine != null) {
      try {
        await for (final raw in engine.stream('POST', '/v1/llm/stream', body: payload)) {
          final event = LlmEvent.fromJson(raw);
          yield event;
          if (event.type == 'done' || event.type == 'error') return;
        }
      } on LocalError catch (e) {
        yield LlmEvent(type: 'error', message: e.message);
      }
      return;
    }

    final client = _newClient();
    try {
      final req = await client.openUrl('POST', _uri('/v1/llm/stream'));
      req.headers.set('x-snevol-token', token);
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));

      final resp = await req.close();
      if (resp.statusCode != 200) {
        final text = await utf8.decoder.bind(resp).join();
        yield LlmEvent(type: 'error', message: 'HTTP ${resp.statusCode}: ${_brief(text)}');
        return;
      }

      final lines =
          resp.transform(utf8.decoder).transform(const LineSplitter());
      await for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data.isEmpty) continue;
        try {
          final event =
              LlmEvent.fromJson(jsonDecode(data) as Map<String, dynamic>);
          yield event;
          if (event.type == 'done' || event.type == 'error') return;
        } catch (_) {
          // 心跳帧或半包，跳过。正文缺字先查这里（见上一条同样位置的说明）。
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  // ---- 知识库 ----

  Future<List<KnowledgeDocInfo>> knowledgeDocs(String pid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/knowledge'));
    return ((data['docs'] as List?) ?? [])
        .map((e) => KnowledgeDocInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  Future<Map<String, dynamic>> createKnowledgeDoc(
    String pid, {
    required String title,
    required String content,
    String kind = 'doc',
    String scope = 'global',
    String scopeRef = '',
    List<String> tags = const [],
    bool always = false,
  }) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge'), body: {
        'title': title,
        'content': content,
        'kind': kind,
        'scope': scope,
        'scope_ref': scopeRef,
        'tags': tags,
        'always': always,
      });

  Future<Map<String, dynamic>> importKnowledgeFiles(
    String pid,
    List<String> paths, {
    String scope = 'global',
    String scopeRef = '',
    bool always = false,
  }) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/import'), body: {
        'paths': paths,
        'scope': scope,
        'scope_ref': scopeRef,
        'always': always,
      });

  Future<Map<String, dynamic>> readKnowledgeDoc(String pid, String kid) =>
      _json('GET', _uri('/v1/projects/$pid/knowledge/$kid'));

  // ---- 全局共享知识库 ----

  /// 全局库列表：自有条目 + 各项目共享出来的引用条目。
  /// 引用条目的 id 是 `~<pid>/<kid>`，带 `project`/`kid` 字段。
  Future<List<Map<String, dynamic>>> globalKnowledge() async {
    final data = await _json('GET', _uri('/v1/knowledge/global'));
    return [
      for (final d in (data['docs'] as List?) ?? const [])
        (d as Map).cast<String, dynamic>()
    ];
  }

  Future<String> globalKnowledgeText(String id) async {
    final data =
        await _json('GET', _uri('/v1/knowledge/global/doc', {'id': id}));
    return '${data['text'] ?? ''}';
  }

  /// 申请写入授权。返回 `{ticket, preview}` —— preview 用来弹确认卡。
  Future<Map<String, dynamic>> prepareGlobalWrite(
      String op, Map<String, dynamic> payload) async {
    final body = <String, dynamic>{...payload, 'op': op};
    return _json('POST', _uri('/v1/knowledge/global/prepare'), body: body);
  }

  /// 凭票执行。**只有界面走这条路**，Agent 的工具拿不到 commit。
  Future<Map<String, dynamic>> commitGlobalWrite(String ticket) =>
      _json('POST', _uri('/v1/knowledge/global/commit'),
          body: {'ticket': ticket});

  /// 共享开关：只改标记，内容留在本书里。不需要授权。
  Future<void> setKnowledgeShared(String pid, String kid, bool shared) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/$kid/share'),
          body: {'shared': shared});

  /// 全局自有条目的版本链（引用型的历史在源项目那边，返回空）。
  Future<List<Map<String, dynamic>>> globalKnowledgeRevisions(String id) async {
    final data = await _json(
        'GET', _uri('/v1/knowledge/global/revisions', {'id': id}));
    return [
      for (final r in (data['revisions'] as List?) ?? const [])
        (r as Map).cast<String, dynamic>()
    ];
  }

  Future<List<String>> globalKnowledgeDiff(String id,
      {String a = '', String b = ''}) async {
    final data = await _json('GET',
        _uri('/v1/knowledge/global/revisions/diff', {'id': id, 'a': a, 'b': b}));
    return [for (final l in (data['lines'] as List?) ?? const []) '$l'];
  }

  /// 授权与写入审计，新的在前。
  Future<List<Map<String, dynamic>>> globalKnowledgeAudit() async {
    final data = await _json('GET', _uri('/v1/knowledge/global/audit'));
    return [
      for (final r in (data['rows'] as List?) ?? const [])
        (r as Map).cast<String, dynamic>()
    ];
  }

  // ---- 版本历史 ----
  Future<List<Map<String, dynamic>>> knowledgeRevisions(
      String pid, String kid) async {
    final data =
        await _json('GET', _uri('/v1/projects/$pid/knowledge/$kid/revisions'));
    return [
      for (final r in (data['revisions'] as List?) ?? const [])
        (r as Map).cast<String, dynamic>()
    ];
  }

  Future<String> knowledgeRevisionText(
      String pid, String kid, String rev) async {
    final data = await _json(
        'GET', _uri('/v1/projects/$pid/knowledge/$kid/revisions/$rev'));
    return '${data['text'] ?? ''}';
  }

  /// 行级 diff，行首 ` ` / `+` / `-`。`a`/`b` 是版本号，`b` 留空表示当前正文。
  Future<List<String>> knowledgeDiff(String pid, String kid,
      {String a = '', String b = ''}) async {
    final data = await _json(
        'GET',
        _uri('/v1/projects/$pid/knowledge/$kid/revisions/diff',
            {'a': a, 'b': b}));
    return [for (final l in (data['lines'] as List?) ?? const []) '$l'];
  }

  /// 回退到某一版。恢复本身也会记一版，可以再反悔。
  Future<void> restoreKnowledge(String pid, String kid, String rev) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/$kid/restore'),
          body: {'rev': rev});

  Future<void> updateKnowledgeDoc(
    String pid,
    String kid,
    Map<String, dynamic> patch,
  ) =>
      _json('PUT', _uri('/v1/projects/$pid/knowledge/$kid'), body: patch);

  Future<void> deleteKnowledgeDoc(String pid, String kid) =>
      _json('DELETE', _uri('/v1/projects/$pid/knowledge/$kid'));

  /// 分组名单 + 每组篇数 + 未分组数。
  Future<Map<String, dynamic>> knowledgeGroups(String pid) =>
      _json('GET', _uri('/v1/projects/$pid/knowledge/groups'));

  Future<Map<String, dynamic>> createKnowledgeGroup(String pid, String name) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/groups'),
          body: {'name': name});

  Future<Map<String, dynamic>> renameKnowledgeGroup(
          String pid, String name, String newName) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/groups/rename'),
          body: {'name': name, 'new_name': newName});

  /// 把一批资料塞进某个组（group 传空串 = 退回未分组）。
  Future<Map<String, dynamic>> assignKnowledgeGroup(
          String pid, List<String> ids, String group) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/groups/assign'),
          body: {'ids': ids, 'group': group});

  /// 解散分组：组里的资料退回未分组，不删资料。
  Future<Map<String, dynamic>> dissolveKnowledgeGroup(String pid, String name) =>
      _json('DELETE',
          _uri('/v1/projects/$pid/knowledge/groups/${Uri.encodeComponent(name)}'));

  Future<Map<String, dynamic>> searchKnowledge(
    String pid,
    String query, {
    int topK = 8,
    String chapterId = '',
    bool includeDisabled = false,
  }) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/search'), body: {
        'query': query,
        'top_k': topK,
        'chapter_id': chapterId,
        'include_disabled': includeDisabled,
      });

  /// 这次写作实际会喂进去的资料块。与真正生成时用的是同一个装配器。
  Future<Map<String, dynamic>> knowledgeBlock(
    String pid, {
    String instruction = '',
    String chapterId = '',
  }) =>
      _json('GET', _uri('/v1/projects/$pid/knowledge-block',
          {'instruction': instruction, 'chapter_id': chapterId}));

  Future<Map<String, dynamic>> rebuildKnowledge(String pid) =>
      _json('POST', _uri('/v1/projects/$pid/knowledge/rebuild'));

  // ---- 技能包 ----

  Future<List<SkillInfo>> skills(String pid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/skills'));
    return ((data['skills'] as List?) ?? [])
        .map((e) => SkillInfo.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  Future<SkillInfo> installSkill(
    String pid, {
    String path = '',
    String content = '',
    bool autoLoad = false,
  }) async {
    final data = await _json('POST', _uri('/v1/projects/$pid/skills/import'),
        body: {'path': path, 'content': content, 'auto_load': autoLoad});
    return SkillInfo.fromJson((data['skill'] as Map).cast<String, dynamic>());
  }

  Future<Map<String, dynamic>> readSkill(String pid, String slug) =>
      _json('GET', _uri('/v1/projects/$pid/skills/$slug'));

  Future<String> readSkillFile(String pid, String slug, String path) async {
    final data = await _json('GET',
        _uri('/v1/projects/$pid/skills/$slug/file', {'path': path}));
    return data['content'] as String? ?? '';
  }

  Future<SkillInfo> setSkillFlags(
    String pid,
    String slug, {
    bool? enabled,
    bool? autoLoad,
  }) async {
    final body = <String, dynamic>{};
    if (enabled != null) body['enabled'] = enabled;
    if (autoLoad != null) body['auto_load'] = autoLoad;
    final data = await _json('PUT', _uri('/v1/projects/$pid/skills/$slug'), body: body);
    return SkillInfo.fromJson((data['skill'] as Map).cast<String, dynamic>());
  }

  Future<SkillInfo> reloadSkill(String pid, String slug) async {
    final data = await _json('POST', _uri('/v1/projects/$pid/skills/$slug/reload'));
    return SkillInfo.fromJson((data['skill'] as Map).cast<String, dynamic>());
  }

  Future<void> deleteSkill(String pid, String slug) =>
      _json('DELETE', _uri('/v1/projects/$pid/skills/$slug'));

  Future<Map<String, dynamic>> skillsPreview(
    String pid, {
    String instruction = '',
    String task = 'write',
  }) =>
      _json('GET', _uri('/v1/projects/$pid/skills-preview',
          {'instruction': instruction, 'task': task}));

  /// 原生选择框。返回 {ok, paths, canceled, error}；失败时前端降级为手填路径。
  Future<Map<String, dynamic>> pickPaths({
    String mode = 'files',
    String title = '',
    String filter = 'doc',
  }) =>
      _json('POST', _uri('/v1/system/pick'),
          body: {'mode': mode, 'title': title, 'filter': filter});

  // ---- 项目会话 ----

  Future<List<ChatTurn>> chat(String pid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/chat'));
    return ((data['turns'] as List?) ?? [])
        .map((e) => ChatTurn.fromJson((e as Map).cast<String, dynamic>()))
        .toList();
  }

  /// 进程级任务台账：切界面/重启后把「正在跑的那一轮」接回来。
  /// 与 chat() 的分工：chat 是结果，jobs 是**当前状态与过程**。
  Future<Map<String, dynamic>> agentJobs(String pid) async {
    final data = await _json('GET', _uri('/v1/projects/$pid/jobs'));
    return data.cast<String, dynamic>();
  }

  Future<void> clearChat(String pid) =>
      _json('DELETE', _uri('/v1/projects/$pid/chat'));

  Future<void> deleteChatTurn(String pid, String turnId) => _json(
        'DELETE',
        _uri('/v1/projects/$pid/chat/${Uri.encodeComponent(turnId)}'),
      );

  /// 导出整本 Markdown，返回落盘路径。
  ///
  /// 方法必须是 GET：引擎侧路由是 `GET /v1/projects/{id}/export?format=`。
  /// 原来这里发 POST + body，落到兜底就是 404，界面上一句
  /// 「导出失败: Exception: not found」—— 导出功能一直是坏的。
  Future<String> exportBook(String pid, {String format = 'txt'}) async {
    final data = await _json(
        'GET', _uri('/v1/projects/$pid/export', {'format': format}));
    return data['path'] as String? ?? '';
  }

  // ---- 自动写作任务（引擎侧 JobQueue 里跑，界面只轮询） ----

  Future<Map<String, dynamic>> createAutoTask(
    String pid, {
    required String goal,
    int chapters = 3,
    String model = '',
  }) =>
      _json('POST', _uri('/v1/projects/$pid/tasks'),
          body: {'goal': goal, 'chapters': chapters, 'model': model});

  Future<Map<String, dynamic>> autoTask(String pid, String tid) =>
      _json('GET', _uri('/v1/projects/$pid/tasks/$tid'));

  /// 续跑：把失败的节点复位后重排。断电、关窗之后回来点这个。
  Future<Map<String, dynamic>> resumeAutoTask(String pid, String tid,
          {String model = ''}) =>
      _json('POST',
          _uri('/v1/projects/$pid/tasks/$tid', {'model': model}));

  // ---- 模型偏好 ----

  /// 电子书导入：先预览，确认后落盘。
  Future<Map<String, dynamic>> importPreview(String path) =>
      _json('POST', _uri('/v1/import/preview'), body: {'path': path});

  Future<Map<String, dynamic>> importCommit(String path, {String title = ''}) =>
      _json('POST', _uri('/v1/import/commit'),
          body: {'path': path, 'title': title});

  /// 段落列表（改写定位用）。
  Future<List<Map<String, dynamic>>> chapterSpans(String pid, String cid) async {
    final data =
        await _json('GET', _uri('/v1/projects/$pid/chapters/$cid/spans'));
    return ((data['spans'] as List?) ?? const [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
  }

  Future<Map<String, dynamic>> rewriteSpans(String pid, String cid,
          {required List<String> spanIds,
          String level = 'rewrite',
          String model = ''}) =>
      _json('POST', _uri('/v1/projects/$pid/chapters/$cid/rewrite'),
          body: {'span_ids': spanIds, 'level': level, 'model': model});

  Future<Map<String, dynamic>> applyRewrite(String pid, String cid,
          {required String revision, List<String>? spanIds}) =>
      _json('POST', _uri('/v1/projects/$pid/chapters/$cid/apply'),
          body: {'revision': revision, 'span_ids': spanIds});

  /// 故事档案：逐章抽取的进度与结果。
  Future<Map<String, dynamic>> bibleStatus(String pid) =>
      _json('GET', _uri('/v1/projects/$pid/bible'));

  Future<Map<String, dynamic>> buildBible(String pid,
          {int limit = 5, String model = ''}) =>
      _json('POST', _uri('/v1/projects/$pid/bible/build'),
          body: {'limit': limit, 'model': model});

  Future<Map<String, dynamic>> continuePlan(String pid,
          {int count = 4, String model = ''}) =>
      _json('POST', _uri('/v1/projects/$pid/continue/plan'),
          body: {'count': count, 'model': model});

  Future<Map<String, dynamic>> continueWrite(String pid,
          {required Map<String, dynamic> item,
          String model = '',
          int targetChars = 2600}) =>
      _json('POST', _uri('/v1/projects/$pid/continue/write'),
          body: {'item': item, 'model': model, 'target_chars': targetChars});

  /// 整本书查找，返回命中位置（用于结果列表和跳转）。
  Future<Map<String, dynamic>> findInBook(String pid, String q,
          {int limit = 80}) =>
      _json('POST', _uri('/v1/projects/$pid/find'),
          body: {'q': q, 'limit': limit});

  /// 整本/单章的批量文本变换（缩进、替换）。一次请求，避免逐章往返。
  Future<Map<String, dynamic>> transform(String pid,
      {required String op,
      String find = '',
      String replace = '',
      String chapterId = ''}) async {
    return _json('POST', _uri('/v1/projects/$pid/transform'), body: {
      'op': op,
      'find': find,
      'replace': replace,
      'chapter_id': chapterId,
    });
  }

  /// 当前会话的上下文构成（不跑也能算）。
  Future<Map<String, dynamic>> contextUsage(String pid, String modelRef,
      {int ctx = 0}) async {
    final data = await _json('GET',
        _uri('/v1/projects/$pid/context', {
          'model': modelRef,
          // 用户设的窗口（300k / 1m）比模型声明优先，交给引擎按它算占比
          if (ctx > 0) 'ctx': '$ctx',
        }));
    return data;
  }

  /// 给某个子代理指定模型（ref 为空 = 跟随主模型）。
  Future<Map<String, ModelPref>> setAgentModel(String agent, String ref) async {
    final data = await _json('PUT', _uri('/v1/prefs/agent'),
        body: {'agent': agent, 'ref': ref});
    return _parsePrefs(data);
  }

  Future<Map<String, ModelPref>> prefs() async {
    final data = await _json('GET', _uri('/v1/prefs'));
    return _parsePrefs(data);
  }

  Future<Map<String, ModelPref>> setModelPref(
    String ref, {
    String? ctx,
    String? effort,
  }) async {
    final body = <String, dynamic>{'ref': ref};
    if (ctx != null) body['ctx'] = ctx;
    if (effort != null) body['effort'] = effort;
    final data = await _json('PUT', _uri('/v1/prefs/model'), body: body);
    return _parsePrefs(data);
  }

  /// 子代理指定模型：{"drafter": "provider/model"}
  Future<Map<String, String>> agentModels() async {
    final data = await _json('GET', _uri('/v1/prefs'));
    final raw = (data['agents'] as Map?) ?? const {};
    return raw.map((k, v) => MapEntry('$k', '$v'));
  }

  Map<String, ModelPref> _parsePrefs(Map<String, dynamic> data) {
    final models = (data['models'] as Map?) ?? const {};
    return models.map((k, v) => MapEntry(
          '$k',
          ModelPref.fromJson((v as Map).cast<String, dynamic>()),
        ));
  }

  // ---- JetHub 登录（手机上不依赖 PC 的凭证） ----
  /// 第一步：换一个登录地址。不碰凭据，纯网络。
  /// 返回 `{account_id, login_url, dart}`；`dart: true` 说明走的是引擎本地实现。
  Future<Map<String, dynamic>> jethubLoginStart(String channel) => _json(
        'POST',
        _uri('/v1/jethub/account/create'),
        body: {'channel': channel},
      );

  /// 第二步：轮询。`done: true` 时凭证已经落盘，之后列表里就能看到账号。
  Future<({bool done, String note})> jethubLoginPoll(
      String channel, String accountId) async {
    final data = await _json('POST', _uri('/v1/jethub/login/poll'),
        body: {'channel': channel, 'account_id': accountId});
    final poll = (data['poll'] as Map?) ?? const {};
    return (done: poll['done'] == true, note: '${poll['note'] ?? ''}');
  }

  void dispose() {}
}
