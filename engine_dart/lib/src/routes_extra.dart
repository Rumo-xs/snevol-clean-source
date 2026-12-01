part of 'http_api.dart';

/// 项目域的其余端点（前端会调、但主路由没覆盖的那些）。
///
/// 约定：**能确定的就真做，做不了的返回 501 并说清原因** —— 绝不返回 404，
/// 因为 404 在界面上和「接口写错了」长得一模一样，用户分不清；
/// 501 至少告诉人"这功能还没搬过来"。
extension ExtraRoutes on EngineServer {
  Future<Object?> tryExtra(HttpRequest req, List<String> seg) async {
    final path = req.uri.path;
    final m = req.method;

    // ---------------------------------------------------------------- 厂商 / 偏好
    if (path == '/v1/providers/meta' && m == 'GET') {
      return {
        'providers': [
          for (final p in registry.all)
            {
              'id': p.id,
              'label': providerLabel(p.id),
              'protocol': p.protocol,
              'base_url': p.baseUrl,
              'models': p.models.length,
              'has_key': registry.keyFor(p.id) != null,
            },
        ],
      };
    }

    if (path == '/v1/prefs/agent' || path == '/v1/prefs/model') {
      final isAgent = path.endsWith('agent');
      final key = isAgent ? 'agent' : 'model';
      final f = File(joinPath([Paths.home, 'prefs.json']));
      final data = textio.readJson(f);
      final prefs =
          data is Map ? data.map((k, v) => MapEntry('$k', v)) : <String, Object?>{};

      // agent 偏好是**按槽位**存的：`agents: {agent: ref, drafter: ref, ...}`。
      //
      // 原来 PUT 直接把整个 body 盖在 `agent` 键上（`{agent:'drafter', ref:…}`），
      // 而前端读的是 `agents`（复数、名字作键）—— 两边对不上，结果是
      // 「选过的正文写作模型永远读不回来，界面一直显示跟随主模型」，
      // 而且每选一次就把上一个槽位的配置整块冲掉。
      if (isAgent) {
        final slots = <String, Object?>{};
        final cur = prefs['agents'];
        if (cur is Map) {
          for (final e in cur.entries) {
            slots['${e.key}'] = e.value;
          }
        }
        // 迁移旧格式：`agent: {agent: 名称, ref: 模型}` → `agents: {名称: 模型}`
        final legacy = prefs['agent'];
        if (legacy is Map) {
          final name = '${legacy['agent'] ?? ''}'.trim();
          final ref = '${legacy['ref'] ?? ''}'.trim();
          if (name.isNotEmpty && ref.isNotEmpty && !slots.containsKey(name)) {
            slots[name] = ref;
          }
        }
        if (m == 'GET') return {'agents': slots};
        if (m == 'PUT' || m == 'POST') {
          final body = await _json(req);
          final name = '${body['agent'] ?? ''}'.trim();
          final ref = '${body['ref'] ?? ''}'.trim();
          if (name.isEmpty) throw ApiError(400, '缺少 agent 名称');
          // 空 ref 表示「跟随主模型」：删掉这个槽位，而不是存一个空串
          if (ref.isEmpty) {
            slots.remove(name);
          } else {
            slots[name] = ref;
          }
          prefs['agents'] = slots;
          prefs.remove('agent');
          f.parent.createSync(recursive: true);
          f.writeAsStringSync(jsonEncode(prefs), flush: true);
          return {'ok': true, 'agents': slots};
        }
        throw ApiError(405, 'method not allowed');
      }

      if (m == 'GET') return {key: prefs[key] ?? <String, Object?>{}};
      if (m == 'PUT' || m == 'POST') {
        prefs[key] = await _json(req);
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(jsonEncode(prefs), flush: true);
        return {'ok': true};
      }
    }

    // ---------------------------------------------------------- 全局知识库
    //
    // 读不需要授权；写必须两步（prepare 出票 → commit 执行）。
    // commit 只在这里暴露，Agent 的工具没有这条路。
    if (path == '/v1/knowledge/global' && m == 'GET') {
      final gk = GlobalKnowledge(store,
          actor: req.headers.value('x-snevol-actor') ?? 'ui');
      return {'docs': gk.list()};
    }
    // 单篇读取用 query 传 id：引用型 id 是 `~pid/kid`，含斜杠，
    // 放进 path 会被再次切段。
    if (path == '/v1/knowledge/global/doc' && m == 'GET') {
      final id = req.uri.queryParameters['id'] ?? '';
      final text = GlobalKnowledge(store).readText(id);
      if (text == null) throw ApiError(404, '条目不存在，或来源项目已删除');
      return {'ok': true, 'id': id, 'text': text};
    }
    // 全局条目的版本历史（引用型的历史在源项目那边，这里返回空）
    if (path == '/v1/knowledge/global/revisions/diff' && m == 'GET') {
      final id = req.uri.queryParameters['id'] ?? '';
      final a = req.uri.queryParameters['a'] ?? '';
      final b = req.uri.queryParameters['b'] ?? '';
      return {
        'ok': true,
        'lines': GlobalKnowledge(store).diffAgainst(id, a, b),
      };
    }
    if (path == '/v1/knowledge/global/revisions' && m == 'GET') {
      final id = req.uri.queryParameters['id'] ?? '';
      final gk = GlobalKnowledge(store);
      return {
        'ok': true,
        'revisions': [for (final r in gk.history(id)) r.toJson()],
      };
    }
    if (path == '/v1/knowledge/global/audit' && m == 'GET') {
      return {'ok': true, 'rows': GlobalKnowledge(store).readAudit()};
    }
    if (path == '/v1/knowledge/global/prepare' && m == 'POST') {
      final body = await _json(req);
      return prepareWrite(
        op: '${body['op'] ?? 'create'}',
        payload: body,
        fromProject: '${body['project_id'] ?? ''}',
      );
    }
    if (path == '/v1/knowledge/global/commit' && m == 'POST') {
      final body = await _json(req);
      final got = takeTicket('${body['ticket'] ?? ''}');
      if (got == null) throw ApiError(400, '授权票据无效或已过期，请重新发起');
      final (op, payload) = got;
      // 「谁改的」照实记：界面操作是 ui，Agent 的工具会带 agent 头。
      // 全局库是公共区，这条比私有库更需要分清楚。
      final gk = GlobalKnowledge(store,
          actor: req.headers.value('x-snevol-actor') ?? 'ui');
      final from = '${payload['project_id'] ?? ''}';
      final target = '${payload['id'] ?? ''}';
      switch (op) {
        case 'create':
          final id = gk.create(payload);
          gk.appendAudit('create', id, 'ok', from);
          return {'ok': true, 'id': id};
        case 'update':
          final ok = gk.update(target, payload);
          gk.appendAudit('update', target, ok ? 'ok' : 'not_found', from);
          if (!ok) throw ApiError(404, '条目不存在（引用型条目要回源项目改）');
          return {'ok': true};
        case 'delete':
          final ok = gk.remove(target);
          gk.appendAudit('delete', target, ok ? 'ok' : 'not_found', from);
          if (!ok) throw ApiError(404, '条目不存在');
          return {'ok': true};
      }
      throw ApiError(400, '未知操作：$op');
    }

    // ---------------------------------------------------------------- 偏好账本
    // 用户说过的「别这么写」不落成一次性对话，落成这本账 —— 之后每次写作都带着。
    final prefMatch = RegExp(r'^/v1/projects/([^/]+)/prefs$').firstMatch(path);
    if (prefMatch != null) {
      // 必须在路由层解码：书名是中文时 path 里是百分号编码，直接用会拼出一条不存在的路径。
      // （`/v1/projects/{pid}` 那条老路由也是这么处理的，见 http_api 的 seg[2]。）
      final pid = Uri.decodeComponent(prefMatch.group(1)!);
      final ledger = PrefsLedger(store.root);
      if (m == 'GET') {
        final rows = ledger.all(pid);
        return {
          'active': [for (final p in rows) if (!p.retired) p.toJson()],
          'retired': [for (final p in rows) if (p.retired) p.toJson()],
        };
      }
      if (m == 'POST') {
        final body = await _json(req);
        final p = ledger.add(
          pid,
          text: '${body['text'] ?? ''}',
          kind: '${body['kind'] ?? ''}',
          scope: '${body['scope'] ?? ''}',
          evidence: '${body['evidence'] ?? ''}',
        );
        if (p == null) throw ApiError(400, 'text 不能为空');
        return {'ok': true, 'preference': p.toJson()};
      }
    }

    final retireMatch =
        RegExp(r'^/v1/projects/([^/]+)/prefs/([^/]+)/retire$').firstMatch(path);
    if (retireMatch != null && (m == 'POST' || m == 'DELETE')) {
      final ok = PrefsLedger(store.root).retire(
          Uri.decodeComponent(retireMatch.group(1)!),
          Uri.decodeComponent(retireMatch.group(2)!));
      if (!ok) throw ApiError(404, '没有这条生效中的偏好');
      return {'ok': true};
    }

    // ---------------------------------------------------------------- 决策台账
    final decMatch = RegExp(r'^/v1/projects/([^/]+)/decisions$').firstMatch(path);
    if (decMatch != null && m == 'GET') {
      final pid = Uri.decodeComponent(decMatch.group(1)!);
      final log = DecisionLog(store.root);
      final rows = log.all(pid);
      return {
        'total': rows.length,
        'decisions': [for (final d in rows) d.toJson()],
        // 直接给拼好的行，排查「模型到底看到了什么」时不用自己拼
        'recent': [for (final d in log.recent(pid)) d.line],
      };
    }

    // ---------------------------------------------------------------- 自动写作任务
    // 一句话 → 一棵任务树（前提/人物/大纲/逐章），后台跑、每步落盘、断电可续。
    final taskList =
        RegExp(r'^/v1/projects/([^/]+)/tasks$').firstMatch(path);
    final taskOne =
        RegExp(r'^/v1/projects/([^/]+)/tasks/([^/]+)$').firstMatch(path);
    if (taskList != null || taskOne != null) {
      final pid =
          Uri.decodeComponent((taskList ?? taskOne)!.group(1)!);
      final tasks = TaskStore(store.root);

      if (taskList != null && m == 'GET') {
        return {'tasks': [for (final t in tasks.list(pid)) t.toJson()]};
      }

      if (taskList != null && m == 'POST') {
        final body = await _json(req);
        final goal = '${body['goal'] ?? ''}'.trim();
        if (goal.isEmpty) throw ApiError(400, 'goal 不能为空');
        _require(pid);
        final task = tasks.create(pid,
            goal: goal, chapters: (body['chapters'] as num?)?.toInt() ?? 3);
        final modelRef = '${body['model'] ?? ''}';
        final runner =
            TaskRunner(store: store, llm: llm, prefs: PrefsLedger(store.root));
        final key = 'autowrite:${task.id}';
        taskEvents[key] = <Map<String, Object?>>[];
        jobs.enqueue(key, 'autowrite', (token) async {
          final ring = taskEvents[key]!;
          void push(Map<String, Object?> ev) {
            ring.add(ev);
            if (ring.length > 200) ring.removeAt(0);
          }

          try {
            await for (final ev
                in runner.run(task, modelRef: modelRef, cancel: token)) {
              push(ev);
            }
          } catch (e) {
            push({'type': 'error', 'message': '$e'});
          }
        }, priority: JobPriority.user);
        return {'task': task.toJson(), 'job': key};
      }

      if (taskOne != null && m == 'GET') {
        final tid = Uri.decodeComponent(taskOne.group(2)!);
        final t = tasks.get(pid, tid);
        if (t == null) throw ApiError(404, '没有这个任务');
        return {'task': t.toJson(), 'events': taskEvents['autowrite:$tid'] ?? const []};
      }
      if (taskOne != null && m == 'POST') {
        // 续跑：把失败的节点复位成 pending，再排一次队
        final tid = Uri.decodeComponent(taskOne.group(2)!);
        final t = tasks.get(pid, tid);
        if (t == null) throw ApiError(404, '没有这个任务');
        for (final n in t.nodes) {
          if (n.phase == 'failed') {
            n.phase = 'pending';
            n.attempts = 0;
            n.error = '';
          }
        }
        t.phase = 'pending';
        tasks.save(t);
        final key = 'autowrite:$tid';
        taskEvents[key] = <Map<String, Object?>>[];
        final modelRef = req.uri.queryParameters['model'] ?? '';
        final runner =
            TaskRunner(store: store, llm: llm, prefs: PrefsLedger(store.root));
        jobs.enqueue(key, 'autowrite', (token) async {
          final ring = taskEvents[key]!;
          void push(Map<String, Object?> ev) {
            ring.add(ev);
            if (ring.length > 200) ring.removeAt(0);
          }

          try {
            await for (final ev
                in runner.run(t, modelRef: modelRef, cancel: token)) {
              push(ev);
            }
          } catch (e) {
            push({'type': 'error', 'message': '$e'});
          }
        }, priority: JobPriority.user);
        return {'task': t.toJson(), 'resumed': true, 'job': key};
      }
    }

    // 复制一家厂商：把原始声明抄一份、换 id，写到用户层再重载。
    // 密钥引用**刻意清空** —— 副本该用自己那把钥匙，共用一把会让人分不清谁在扣费。
    // -------------------------------------------------- 通用接入：探测模型
    //
    // 接一个自定义端点时，模型 id 得一个一个敲 —— 可用户根本不知道上游有哪些。
    // 这里打一次 `{base_url}/models`，把上游自报的清单拿回来。
    //
    // 兼容三种形态：OpenAI 的 `{data:[{id}]}`、少数网关直接返回数组、
    // 以及 `{models:[...]}`。anthropic 也是 `{data:[{id}]}`，所以同一套能吃下。
    if (path == '/v1/providers/discover' && m == 'POST') {
      final body = await _json(req);
      final rawBase = _requireString(body, 'base_url').trim();
      if (rawBase.isEmpty) throw ApiError(400, 'base_url 不能为空');
      final base = rawBase.replaceFirst(RegExp(r'/+$'), '');
      // 密钥：优先用请求里带的一次性 key；没带就取该厂商已保存的
      var key = _requireString(body, 'api_key').trim();
      final pid = _requireString(body, 'provider_id').trim();
      if (key.isEmpty && pid.isNotEmpty) key = registry.keyFor(pid) ?? '';

      final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      try {
        final r = await client.getUrl(Uri.parse('$base/models'));
        if (key.isNotEmpty) r.headers.set('Authorization', 'Bearer $key');
        r.headers.set('Accept', 'application/json');
        final resp = await r.close().timeout(const Duration(seconds: 25));
        final text = await utf8.decoder.bind(resp).join();
        if (resp.statusCode >= 400) {
          throw ApiError(400,
              '上游返回 HTTP ${resp.statusCode}：${text.length > 200 ? text.substring(0, 200) : text}');
        }
        final Object? decoded = text.trim().isEmpty ? null : jsonDecode(text);
        final List<Object?> raw;
        if (decoded is List) {
          raw = decoded;
        } else if (decoded is Map) {
          raw = (decoded['data'] as List?) ?? (decoded['models'] as List?) ?? const [];
        } else {
          raw = const [];
        }
        final models = <Map<String, Object?>>[];
        for (final e in raw) {
          if (e is String) {
            if (e.trim().isNotEmpty) models.add({'id': e.trim()});
            continue;
          }
          if (e is! Map) continue;
          final id = '${e['id'] ?? e['name'] ?? ''}'.trim();
          if (id.isEmpty) continue;
          models.add({
            'id': id,
            if (e['owned_by'] != null) 'owned_by': '${e['owned_by']}',
            if (e['context_window'] != null) 'ctx_in': e['context_window'],
          });
        }
        models.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
        return {'ok': true, 'count': models.length, 'models': models};
      } on SocketException catch (e) {
        throw ApiError(400, '连不上 $base：${e.message}');
      } finally {
        client.close(force: true);
      }
    }

    final dupMatch = RegExp(r'^/v1/providers/([^/]+)/duplicate$').firstMatch(path);
    if (dupMatch != null && m == 'POST') {
      final srcId = Uri.decodeComponent(dupMatch.group(1)!);
      final newId = (req.uri.queryParameters['new_id'] ?? '').trim();
      if (!RegExp(r'^[a-z0-9][a-z0-9._-]{0,40}$').hasMatch(newId)) {
        throw ApiError(400, '新 id 只能用小写字母、数字和 . _ -');
      }
      if (registry.all.any((p) => p.id == newId)) {
        throw ApiError(409, '已存在同名厂商：$newId');
      }
      final src = registry.all.where((p) => p.id == srcId).toList();
      if (src.isEmpty) throw ApiError(404, '厂商不存在：$srcId');

      final copy = Map<String, Object?>.from(src.first.raw);
      copy['id'] = newId;
      copy['label'] = '${copy['label'] ?? srcId} 副本';
      final auth = copy['auth'];
      if (auth is Map) {
        final a = Map<String, Object?>.from(auth.map((k, v) => MapEntry('$k', v)));
        a['key_ref'] = '';
        copy['auth'] = a;
      }
      final dir = Directory(joinPath([Paths.home, 'providers']))
        ..createSync(recursive: true);
      File(joinPath([dir.path, '$newId.json']))
          .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(copy),
              flush: true);
      registry.reload();
      return {'ok': true, 'id': newId};
    }

    // 探测单个模型：发一条 max_tokens=8 的真实请求。
    // 「配置对不对」只有真打一次才知道，别靠猜（这是 README 里的原话）。
    //
    // 模型 id 段必须允许斜杠：本库所有模型 id 都带 `厂商/模型` 前缀
    // （`qodercn/qmodel_4max`、`buddy/deepseek-v4.1-flash`…）。写成 `([^/]+)`
    // 的话整条路径多出两段，正则不匹配 → 落到末尾的 404 not found，
    // 界面上只显示「失败 · Except…」，看起来像配置写错，其实是路由没匹配上。
    // Python 侧早就踩过同一个坑（`{model_id:path}`，见 api/app.py），这里对齐。
    final probeMatch =
        RegExp(r'^/v1/providers/([^/]+)/models/(.+)/probe$').firstMatch(path);
    if (probeMatch != null && m == 'POST') {
      final id = _dec(probeMatch.group(1)!);
      final mid = _dec(probeMatch.group(2)!);
      final started = DateTime.now();
      try {
        final (reply, spec, model) = await llm.call(
          modelRef: '$id/$mid',
          messages: [
            {'role': 'user', 'content': 'ping'}
          ],
          // 16 而不是 8：gpt-5.6-luna / gpt-6-luna 那类上游把 max_tokens
          // 映射成 max_output_tokens，最小值 16，8 会被 400 拒掉。
          maxTokens: 16,
          purpose: 'probe',
        );
        return {
          'ok': true,
          'provider': spec.id,
          'model': model.id,
          'latency_ms': DateTime.now().difference(started).inMilliseconds,
          'reply': reply.content,
        };
      } catch (e) {
        // 探测失败是**正常结果**，不是服务器错误 —— 回 200 + ok:false，界面才能显示原因
        return {
          'ok': false,
          'error': '$e',
          'latency_ms': DateTime.now().difference(started).inMilliseconds,
        };
      }
    }

    // 向上游要模型清单：网关的模型名通常不可猜，必须拉一次让人选
    final remoteMatch =
        RegExp(r'^/v1/providers/([^/]+)/remote-models$').firstMatch(path);
    if (remoteMatch != null && m == 'GET') {
      final id = Uri.decodeComponent(remoteMatch.group(1)!);
      final hit = registry.all.where((p) => p.id == id).toList();
      if (hit.isEmpty) throw ApiError(404, '厂商不存在：$id');
      return _remoteModels(hit.first.baseUrl, registry.keyFor(id) ?? '');
    }
    if (path == '/v1/providers/remote-models' && m == 'POST') {
      final body = await _json(req);
      final baseUrl = _requireString(body, 'base_url').trim();
      if (baseUrl.isEmpty) throw ApiError(400, 'base_url 不能为空');
      var key = _requireString(body, 'key').trim();
      final draftId = _requireString(body, 'provider_id').trim();
      // 草稿态也能拉：没给 key 就用已保存的那把
      if (key.isEmpty && draftId.isNotEmpty) key = registry.keyFor(draftId) ?? '';
      return _remoteModels(baseUrl, key);
    }

    // ---------------------------------------------------------------- 系统
    if (path == '/v1/system/jobs' && m == 'GET') {
      return {
        'ok': true,
        'inflight': jobs.runningCount,
        'queued': jobs.queuedCount,
        'jobs': [
          for (final s in jobs.snapshots)
            {
              'key': s.key,
              'kind': s.kind,
              'state': s.state.name,
              'started_at': s.startedAt,
            }
        ],
      };
    }
    if (path == '/v1/system/integrity' && m == 'GET') {
      return _integrityScan(store);
    }
    if (path == '/v1/system/integrity/repair' && m == 'POST') {
      return _integrityRepair(store);
    }
    if (path == '/v1/system/pick' && m == 'POST') {
      // 引擎没有 UI，弹不了系统对话框。前端拿到 ok:false 会退化成「手填路径」，
      // 桌面端则优先走原生选择器 —— 这里如实说清楚，别假装弹过。
      return {
        'ok': false,
        'canceled': false,
        'paths': <String>[],
        'error': '引擎不弹系统对话框：桌面端用「选择文件」，其它端手填路径',
      };
    }

    // 界面启动就会拉这两个：一个渲染"文件"面板，一个渲染用量条。
    // ---------------------------------------------------------------- 工作区 / 最近调用
    // 界面启动就会拉这两个：一个渲染"文件"面板，一个渲染用量条。
    if (path == '/v1/workspace/tree' && m == 'GET') {
      return {'entries': _workspaceTree(store.root)};
    }
    // 单个文件的读 / 写 / 新建。路径一律当**相对书库根**解析，并挡掉穿越。
    if (path == '/v1/workspace/file') {
      if (m == 'GET') {
        final rel = req.uri.queryParameters['path'] ?? '';
        final f = _wsFile(store.root, rel);
        if (!f.existsSync()) throw ApiError(404, '文件不存在：$rel');
        return {'path': rel, 'content': textio.readText(f)};
      }
      final body = await _json(req);
      final rel = _requireString(body, 'path').trim();
      if (rel.isEmpty) throw ApiError(400, '路径不能为空');
      final f = _wsFile(store.root, rel);
      if (m == 'POST' && f.existsSync()) throw ApiError(409, '文件已存在：$rel');
      if (m == 'PUT' && !f.existsSync()) throw ApiError(404, '文件不存在：$rel');
      if (m == 'PUT' || m == 'POST') {
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(_requireString(body, 'content'), flush: true);
        return {'ok': true, 'path': rel};
      }
    }
    if (path == '/v1/usage/recent' && m == 'GET') {
      final limit = int.tryParse(req.uri.queryParameters['limit'] ?? '') ?? 30;
      // 面板叫「**本项目**的请求日志」，所以默认就该按书过滤。
      // 不传 project 才回全局 —— 设置页的用量页要的是全局。
      final only = (req.uri.queryParameters['project'] ?? '').trim();
      final rows = [
        for (final r in usage.all())
          if (only.isEmpty || r.bookId == only) r
      ];
      return {
        'runs': [
          for (var i = rows.length - 1; i >= 0 && i >= rows.length - limit; i--)
            {
              'id': i + 1,
              'task': rows[i].purpose,
              'provider': rows[i].provider,
              'model': '${rows[i].provider}/${rows[i].model}',
              'input_tokens': rows[i].inputTokens,
              'output_tokens': rows[i].outputTokens,
              'cached_tokens': rows[i].cachedTokens,
              'cost': 0,
              'ok': rows[i].ok,
              'error': rows[i].error,
              'duration_ms': rows[i].ms,
              // 新增四列：这四列是「这一轮结束没有」的唯一入口。
              'finish': rows[i].finish,
              'end': rows[i].streamEnd,
              'frames': rows[i].frames,
              'cut': rows[i].cut,
            },
        ],
      };
    }

    // ---------------------------------------------------------------- 导入
    // 收的是**文件路径**，不是正文 —— 前端就是这么传的。解析在 import_book.dart。
    // ---- 提示词：读全部 / 改一个（写完 500ms 内生效） ----
    if (path == '/v1/prompts' && m == 'GET') {
      final store = PromptStore.instance;
      return {
        'slots': store.snapshot(),
        'missing': store.missing(),
        'dir': store.dir,
      };
    }
    if (path == '/v1/prompts' && m == 'PUT') {
      final body = await _json(req);
      final key = _requireString(body, 'key').trim();
      final text = _requireString(body, 'text');
      if (key.isEmpty) throw ApiError(400, '缺少 key');
      try {
        PromptStore.instance.save(key, text);
      } catch (e) {
        throw ApiError(400, '$e');
      }
      return {'ok': true, 'key': key};
    }

    if (path == '/v1/import/preview' && m == 'POST') {
      final body = await _json(req);
      final filePath = _requireString(body, 'path').trim();
      if (filePath.isEmpty) throw ApiError(400, '文件路径不能为空');
      ImportResult r;
      try {
        r = importEbook(filePath);
      } catch (e) {
        // 解析失败要说清是哪一步失败的，不能让界面只看到一句「异常」
        throw ApiError(400, '$e');
      }
      return {
        'ok': true,
        'file': r.file,
        'format': r.format,
        'encoding': r.encoding,
        'count': r.chapters.length,
        'total_chars': r.totalChars,
        'chapters': [
          for (final c in r.chapters)
            {
              'title': c.title.length > 60 ? c.title.substring(0, 60) : c.title,
              'first_line': _firstLine(c.body),
              'chars': c.body.length,
            }
        ],
      };
    }
    if (path == '/v1/import/commit' && m == 'POST') {
      final body = await _json(req);
      final filePath = _requireString(body, 'path').trim();
      if (filePath.isEmpty) throw ApiError(400, '文件路径不能为空');
      ImportResult r;
      try {
        r = importEbook(filePath);
      } catch (e) {
        throw ApiError(400, '$e');
      }
      if (r.chapters.isEmpty) throw ApiError(400, '解析后没有正文');

      final title = _requireString(body, 'title').trim();
      final name = title.isNotEmpty ? title : _stem(r.file);
      final project = store.create(name,
          premise: _requireString(body, 'premise'),
          genre: _requireString(body, 'genre'));
      // 章节标题**必须去重**：全本合集常有两卷都从「第 1 章」开始
      // （实测一份 143 章的文件里有 19 个重名标题）。
      // 原来直接 addChapter 会抛「同名章节已存在」，前 30 章已经落盘、
      // 导入中断，用户重试又建一本新书 —— 于是攒出一堆同名残骸。
      final used = <String>{};
      try {
        for (final c in r.chapters) {
          final base = c.title.trim();
          var name = base;
          var n = 2;
          while (used.contains(name)) {
            name = '$base（$n）';
            n++;
          }
          used.add(name);
          final ch = store.addChapter(project.id, name);
          store.writeChapter(project.id, ch.id, c.body);
        }
      } catch (e) {
        // 建到一半失败不能留半本书：用户看到 30 章会以为导完了，
        // 再试一次又多一本。整个刚建的目录删掉再抛。
        try {
          final dir = Directory(joinPath([store.root, project.id]));
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } catch (_) {
          // 删不掉也不挡原始错误
        }
        rethrow;
      }
      // 字段名照 Python 版 `import_book.commit`：`project_id` / `title` / `chapters`。
      // 界面读的是 `got['project_id'] as String`，少这一项就是空指针。
      return {
        'ok': true,
        'project_id': project.id,
        'title': project.title,
        'chapters': r.chapters.length,
        'total_chars': r.totalChars,
        'encoding': r.encoding,
        'project': project.toJson(),
      };
    }

    // ---------------------------------------------------------------- 项目级
    if (seg.length >= 3 && seg[0] == 'v1' && seg[1] == 'projects') {
      final pid = Uri.decodeComponent(seg[2]);
      final rest = seg.length > 3 ? seg.sublist(3) : const <String>[];
      final book = store.get(pid);

      // ---- 外置大脑：目录树 / 检索轨迹，给前端与探针看，不改正文管线。
      if (rest.length == 1 && rest[0] == 'brain' && m == 'GET') {
        _require(pid);
        final bs = BrainStore(store);
        final traceFile = File(bs.tracesOf(pid));
        final traces = <Object?>[];
        if (traceFile.existsSync()) {
          for (final line in textio.readText(traceFile).split('\n')) {
            if (line.trim().isEmpty) continue;
            try {
              traces.add(jsonDecode(line));
            } catch (_) {}
          }
        }
        return {
          'tree': bs.tree(pid),
          'nodes': [for (final n in bs.nodes(pid)) n.toJson()],
          'traces': traces.length > 30 ? traces.sublist(traces.length - 30) : traces,
        };
      }
      if (rest.length == 2 && rest[0] == 'brain' && rest[1] == 'find' && m == 'POST') {
        _require(pid);
        final body = await _json(req);
        final q = _requireString(body, 'query', required: true).trim();
        final scope = '${body['scope'] ?? ''}'.trim();
        final hits = BrainStore(store).find(pid, q, scope: scope);
        return {
          'hits': [
            for (final h in hits)
              {'uri': h.node.uri, 'l0': h.node.l0, 'score': h.score, 'trace': h.trace},
          ],
        };
      }

      if (rest.length == 1 && rest[0] == 'rename' && m == 'POST') {
        final body = await _json(req);
        final title = _requireString(body, 'title', required: true).trim();
        if (title.isEmpty) throw ApiError(400, '书名不能为空');
        return {'ok': true, 'project': _renameProject(pid, title)};
      }

      if (rest.length == 1 && rest[0] == 'export' && m == 'GET') {
        _require(pid);
        return _export(pid, req.uri.queryParameters['format'] ?? 'md');
      }

      if (rest.length == 1 && rest[0] == 'find' && m == 'POST') {
        _require(pid);
        final body = await _json(req);
        final q = _requireString(body, 'q').trim();
        if (q.isEmpty) return {'ok': true, 'total': 0, 'hits': <Object>[]};
        return _find(pid, q, (body['limit'] as num?)?.toInt() ?? 20);
      }

      if (rest.length == 1 && rest[0] == 'health' && m == 'GET') {
        _require(pid);
        return _integrity(pid);
      }

      if (rest.length == 1 && rest[0] == 'context' && m == 'GET') {
        final p = _require(pid);
        final cid = req.uri.queryParameters['chapter_id'] ?? '';
        final ctxOverride =
            int.tryParse(req.uri.queryParameters['ctx'] ?? '') ?? 0;
        final kb = KnowledgeBase(store);
        // 只给索引，不再把常驻文档整篇塞进来（和对话时的装配保持一致）
        final indexText = kb.indexBlock(pid);
        final always = indexText.isEmpty ? <String>[] : <String>[indexText];
        final vol = cid.isEmpty ? 0 : (p.chapter(cid)?.volume ?? 0);
        final rules = PrefsLedger(store.root)
            .hardRulesFor(pid, chapterId: cid, volume: vol);
        final pack = assemble(p,
            chapterId: cid,
            chapterText: cid.isEmpty ? '' : store.readChapter(pid, cid),
            knowledge: always,
            hardRules: rules,
            // 与对话时同一份装配：技能包也算进上下文，否则圆饼少一大块
            skills: SkillStore(store).systemAddon(pid));
        // 形状按 Python 的 context_snapshot：{used, actual, limit, parts:[{key,label,tokens}]}。
        // 界面侧把它画成圆饼，读的是 `tokens` 与 `limit` —— 少一个就画不出来。
        final wantModel = req.uri.queryParameters['model'] ?? '';
        ModelSpec? spec;
        for (final pv in registry.all) {
          final m = wantModel.isEmpty ? pv.models.firstOrNull : pv.model(wantModel);
          if (m != null) {
            spec = m;
            break;
          }
        }
        // 系统提示词（含技能包、文风锚点、硬规矩）也是发给模型的 token，
        // 之前只统计 blocks，于是"0.4% / 459 token"这种明显不对的数。
        final parts = [
          if (pack.system.trim().isNotEmpty)
            {
              'key': 'system',
              'label': '系统提示词（含技能包）',
              'tokens': (pack.system.length / 1.6).round(),
              'chars': pack.system.length,
              'clipped': false,
            },
          for (final b in pack.blocks)
            {
              'key': b.key,
              'label': b.label,
              'tokens': (b.text.length / 1.6).round(),
              'chars': b.text.length,
              'clipped': b.clipped,
            },
        ];
        return {
          'ok': true,
          'used': parts.fold<int>(0, (n, x) => n + (x['tokens'] as int)),
          'actual': 0,
          // 用户手动设过窗口就以他设的为准：模型声明里 opencode 是 128k、
          // jethub 是 1m，但界面上选 300k 时该按 300k 算。
          'limit': ctxOverride > 0 ? ctxOverride : (spec?.ctxIn ?? 128000),
          'chars': pack.chars,
          'parts': parts,
          // 规矩在 system 里，不是上下文块 —— 单独列出来，界面才看得见「它记住了什么」
          'rules': rules,
        };
      }

      if (rest.isNotEmpty && rest[0] == 'bible') {
        if (rest.length == 1 && m == 'GET') {
          final f = File(joinPath([store.root, pid, 'bible.md']));
          return {'ok': true, 'bible': f.existsSync() ? textio.readText(f) : ''};
        }
        if ((rest.length == 1 && m == 'POST') ||
            (rest.length == 2 && rest[1] == 'build' && m == 'POST')) {
          final text = await _buildBible(_require(pid));
          File(joinPath([store.root, pid, 'bible.md']))
            ..parent.createSync(recursive: true)
            ..writeAsStringSync(text, flush: true);
          return {'ok': true, 'bible': text};
        }
      }

      // ------------------------------------------------------------ 章节附加
      if (rest.length == 3 && rest[0] == 'chapters') {
        final cid = Uri.decodeComponent(rest[1]);
        final op = rest[2];
        if (book == null) throw ApiError(404, '项目不存在');
        final ch = book.chapter(cid);
        if (ch == null) throw ApiError(404, '章节不存在');

        if (op == 'plan') {
          if (m == 'GET') return {'plan': _planOf(ch)};
          // 前端用的是 PUT（patch 语义），POST 是旧约定，两个都认
          if (m == 'POST' || m == 'PUT') {
            final body = await _json(req);
            if (body.containsKey('pov')) ch.pov = _requireString(body, 'pov');
            if (body.containsKey('summary')) ch.summary = _requireString(body, 'summary');
            if (body['beats'] is List) {
              ch.beats = [for (final b in body['beats'] as List) '$b'];
            }
            if (body['cast'] is List) {
              ch.cast = [for (final c in body['cast'] as List) '$c'];
            }
            if (body['debts'] is List) {
              ch.debts = [for (final d in body['debts'] as List) '$d'];
            }
            store.save(book);
            return {'ok': true, 'plan': _planOf(ch)};
          }
        }

        if (op == 'spans' && m == 'GET') {
          final text = store.readChapter(pid, cid);
          final spans = <Map<String, Object?>>[];
          var start = 0;
          for (final raw in text.split('\n')) {
            if (raw.trim().isNotEmpty) {
              spans.add({
                'index': spans.length,
                'start': start,
                'end': start + raw.length,
                'chars': raw.length,
                'preview': raw.length <= 60 ? raw : '${raw.substring(0, 60)}…',
              });
            }
            start += raw.length + 1;
          }
          return {'chapter_id': cid, 'spans': spans, 'chars': text.length};
        }

        if (op == 'apply' && m == 'POST') {
          final body = await _json(req);
          final start = (body['start'] as num?)?.toInt() ?? -1;
          final end = (body['end'] as num?)?.toInt() ?? -1;
          final text = store.readChapter(pid, cid);
          if (start < 0 || end < start || end > text.length) {
            throw ApiError(400, '选区超出正文范围');
          }
          final saved = store.writeChapter(
              pid, cid, text.replaceRange(start, end, _requireString(body, 'text')));
          return {'ok': true, 'words': saved.words};
        }

        if (op == 'impact') {
          final body = m == 'POST' ? await _json(req) : <String, Object?>{};
          final entities = [
            for (final e in (body['entities'] as List?) ?? const []) '$e'
          ];
          if (entities.isEmpty) return {'ok': true, 'hits': <Object>[]};
          final hits = <Map<String, Object?>>[];
          for (final c in book.ordered()) {
            if (c.id == cid) continue;
            final text = store.readChapter(pid, c.id);
            final found = entities.where(text.contains).toList();
            if (found.isNotEmpty) {
              hits.add({'chapter_id': c.id, 'title': c.display, 'entities': found});
            }
          }
          return {'ok': true, 'hits': hits};
        }

        if (op == 'summary' && m == 'POST') return _summarize(book, ch, pid);
        if (op == 'review' && m == 'POST') return _review(book, ch, pid);
        if (op == 'rewrite' && m == 'POST') {
          final body = await _json(req);
          return _rewrite(book, ch, pid, _requireString(body, 'instruction'),
              _requireString(body, 'selection'));
        }
      }

      // ------------------------------------------------------------ 续写
      if (rest.length == 2 && rest[0] == 'continue' && m == 'POST') {
        final p = _require(pid);
        final body = await _json(req);
        final ch = p.chapter(_requireString(body, 'chapter_id'));
        if (ch == null) throw ApiError(404, '章节不存在');
        final instruction = _requireString(body, 'instruction');
        if (rest[1] == 'plan') return _planNext(p, ch, instruction);
        if (rest[1] == 'write') {
          await _continueWrite(req, p, ch, instruction);
          return EngineServer._sseHandled;
        }
      }

      // ------------------------------------------------------------ 知识库
      if (rest.isNotEmpty && rest[0] == 'knowledge') {
        _require(pid);
        // 版本链要记「谁改的」：界面操作默认 ui，Agent 的工具会带 agent 头。
        final kb = KnowledgeBase(store,
            actor: req.headers.value('x-snevol-actor') ?? 'ui');

        if (rest.length == 1 && m == 'GET') {
          // 老书（固有知识库上线前建的）第一次打开补一次：分组与两篇文档
          // 不补的话，界面上永远看不到「固有知识库」，还会以为功能没做。
          try {
            BuiltinKit(store).ensureIfMissing(pid);
          } catch (_) {}
          final docs = [for (final d in kb.listDocs(pid)) d.toJson()];
          // **别的项目共享过来的，也要出现在这本的知识库里。**
          //
          // 以前只返回本项目的文档，共享条目只活在单独的「全局库」面板里 ——
          // 用户在一本书里开了共享、切到另一本书的知识库就找不到，以为是没生效。
          // 现在并进来，用 origin=ref 标明来源，界面据此显示「来自《某书》」且只读。
          try {
            for (final g in GlobalKnowledge(store).list()) {
              if ('${g['origin']}' != 'ref') continue;
              final from = '${g['project'] ?? ''}';
              if (from.isEmpty || from == pid) continue;
              final kid = '${g['kid'] ?? ''}';
              docs.add({
                'id': '${g['id']}', // ~pid/kid
                'title': '${g['title'] ?? kid}',
                'kind': '${g['kind'] ?? 'doc'}',
                'group': '${g['group'] ?? ''}',
                'tags': g['tags'] ?? const <String>[],
                'chars': g['chars'] ?? 0,
                'updated': g['updated'] ?? 0,
                'enabled': true,
                'always': false,
                'shared': true,
                'origin': 'ref',
                'source': 'shared',
                'project': from,
                'kid': kid,
                'scope_label': '共享',
                'preview': '来自《$from》',
              });
            }
          } catch (_) {
            // 全局库读不出来不该影响本项目列表
          }
          return {'docs': docs};
        }
        // 粘贴新建：前端传的是 content，不是 text（import 那条才是 text）
        //
        // **允许空正文**：用户先建个空本子、再慢慢写，是最常见的用法；
        // 以前这里硬要 content 非空，界面上「填了标题点保存」直接被 400 拒掉，
        // 看起来就是「新建保存不了」。只要求标题和正文不能同时为空。
        if (rest.length == 1 && m == 'POST') {
          final body = await _json(req);
          final content = _requireString(body, 'content');
          final titleRaw = _requireString(body, 'title');
          if (content.trim().isEmpty && titleRaw.trim().isEmpty) {
            throw ApiError(400, '标题和正文不能都为空');
          }
          final tags = [
            for (final t in (body['tags'] as List?) ?? const []) '$t'
          ];
          final id = kb.addDoc(pid,
              title: _or(titleRaw, '未命名资料'),
              text: content,
              kind: _or(_requireString(body, 'kind'), 'doc'),
              scope: _or(_requireString(body, 'scope'), 'global'),
              scopeRef: _requireString(body, 'scope_ref'),
              group: _requireString(body, 'group'),
              tags: tags,
              always: body['always'] == true,
              source: 'paste');
          final created = kb.listDocs(pid).where((d) => d.id == id).firstOrNull;
          return {
            'ok': true,
            'id': id,
            'doc': created?.toJson(),
            'docs': kb.listDocs(pid).length,
          };
        }
        // 改一篇已有资料。patch 语义：只改传上来的字段。
        if (rest.length == 2 && m == 'PUT') {
          final kid = Uri.decodeComponent(rest[1]);
          final body = await _json(req);
          final ok = kb.updateDoc(pid, kid,
              title: body.containsKey('title') ? _requireString(body, 'title') : null,
              text: body.containsKey('content') ? _requireString(body, 'content') : null,
              kind: body.containsKey('kind') ? _requireString(body, 'kind') : null,
              scope: body.containsKey('scope') ? _requireString(body, 'scope') : null,
              scopeRef:
                  body.containsKey('scope_ref') ? _requireString(body, 'scope_ref') : null,
              group: body.containsKey('group') ? _requireString(body, 'group') : null,
              tags: body['tags'] is List
                  ? [for (final t in body['tags'] as List) '$t']
                  : null,
              always: body.containsKey('always') ? body['always'] == true : null);
          if (!ok) throw ApiError(404, '文档不存在：$kid');
          return {'ok': true, 'doc': kb.listDocs(pid).firstWhere((d) => d.id == kid).toJson()};
        }
        if (rest.length == 2 && rest[1] == 'import' && m == 'POST') {
          final body = await _json(req);
          final text = _requireString(body, 'text');
          if (text.trim().isEmpty) throw ApiError(400, '正文为空');
          final id = kb.addDoc(pid,
              title: _requireString(body, 'title'),
              text: text,
              kind: _or(_requireString(body, 'kind'), 'doc'),
              scope: _or(_requireString(body, 'scope'), 'global'),
              scopeRef: _requireString(body, 'scope_ref'),
              always: body['always'] == true,
              source: _or(_requireString(body, 'source'), 'paste'));
          return {'ok': true, 'id': id, 'docs': kb.listDocs(pid).length};
        }
        if (rest.length == 2 && rest[1] == 'search') {
          // 键名兼容：界面发的是 `query` / `top_k`，引擎原来只认 `q` / `limit`，
          // 而缺失的 `q` 会被 `_requireString` 当成空串 —— 于是检索"成功"返回 0 条，
          // 界面上连个错误都没有。这种静默失败比报错难查得多。
          final body = m == 'POST' ? await _json(req) : <String, Object?>{};
          final q = m == 'POST'
              ? (_requireString(body, 'query').isNotEmpty
                  ? _requireString(body, 'query')
                  : _requireString(body, 'q'))
              : (req.uri.queryParameters['q'] ??
                  req.uri.queryParameters['query'] ??
                  '');
          final limit = int.tryParse(req.uri.queryParameters['limit'] ?? '') ??
              (body['top_k'] as num?)?.toInt() ??
              6;
          final hits = kb.search(pid, q, limit: limit);
          final byId = {for (final d in kb.listDocs(pid)) d.id: d};
          return {
            'ok': true,
            'total': hits.length,
            'hits': [
              for (final h in hits)
                {
                  'doc_id': h.docId,
                  'title': h.title,
                  'heading': h.heading,
                  'snippet': h.snippet,
                  'score': h.score,
                  // 这三个前端一直在读，引擎从来没给过
                  'chars': byId[h.docId]?.chars ?? 0,
                  'always': byId[h.docId]?.always ?? false,
                  'group': byId[h.docId]?.group ?? '',
                  'source': h.source,
                  'project': h.project,
                },
            ],
          };
        }
        if (rest.length == 2 && rest[1] == 'rebuild' && m == 'POST') {
          kb.search(pid, '的', limit: 1);            // 触发索引重建
          final docs = kb.listDocs(pid);
          return {
            'ok': true,
            'docs': docs.length,
            'chunks': docs.fold<int>(0, (n, d) => n + d.chunks),
          };
        }
        if (rest.length == 2 && rest[1] == 'block' && m == 'GET') {
          final docs = kb.alwaysDocs(pid);
          final buf = StringBuffer();
          for (final d in docs) {
            buf
              ..writeln('## ${d.title}')
              ..writeln(kb.readText(pid, d.id));
          }
          return {'text': buf.toString().trim(), 'docs': docs.length};
        }
        // ---- 分组。必须排在 /knowledge/{kid} 兜底之前：
        // 否则 "groups" 会被当成一篇资料的 id 吃掉。
        if (rest.length >= 2 && rest[1] == 'groups') {
          if (rest.length == 2 && m == 'GET') {
            try {
              BuiltinKit(store).ensureIfMissing(pid);
            } catch (_) {}
            final docs = kb.listDocs(pid);
            final counts = <String, int>{};
            for (final d in docs) {
              if (d.group.isNotEmpty) counts[d.group] = (counts[d.group] ?? 0) + 1;
            }
            // 文档里有、名单里没有的组（别处写进来 / 老数据）也要露面，
            // 否则界面上会有一批资料"不属于任何组"却不在未分组里。
            final names = [...kb.groupList(pid)];
            for (final g in counts.keys) {
              if (!names.contains(g)) names.add(g);
            }
            return {
              'ok': true,
              'groups': names,
              'counts': counts,
              'ungrouped': docs.where((d) => d.group.isEmpty).length,
            };
          }
          if (rest.length == 2 && m == 'POST') {
            final body = await _json(req);
            return {'ok': true, 'groups': kb.createGroup(pid, _requireString(body, 'name'))};
          }
          if (rest.length == 3 && rest[2] == 'rename' && m == 'POST') {
            final body = await _json(req);
            final moved = kb.renameGroup(pid,
                _requireString(body, 'name'), _requireString(body, 'new_name'));
            return {'ok': true, 'moved': moved, 'groups': kb.groupList(pid)};
          }
          if (rest.length == 3 && rest[2] == 'assign' && m == 'POST') {
            final body = await _json(req);
            final ids = [for (final i in (body['ids'] as List?) ?? const []) '$i'];
            final moved = kb.assignGroup(pid, ids, _requireString(body, 'group'));
            return {'ok': true, 'moved': moved, 'groups': kb.groupList(pid)};
          }
          if (rest.length == 3 && m == 'DELETE') {
            final moved = kb.dissolveGroup(pid, Uri.decodeComponent(rest[2]));
            return {'ok': true, 'moved': moved, 'groups': kb.groupList(pid)};
          }
        }
        // 共享开关：只改标记，内容留在本书里。
        // 全局库靠引用读它，所以这里不需要走授权 ——
        // 授权管的是「往公共区写新东西」，不是「让已有的这条露出来」。
        if (rest.length == 3 && rest[2] == 'share' && m == 'POST') {
          final kid = Uri.decodeComponent(rest[1]);
          final body = await _json(req);
          final on = body['shared'] == true;
          if (!kb.setShared(pid, kid, on)) throw ApiError(404, '文档不存在');
          return {'ok': true, 'shared': on};
        }

        // ---- 版本历史 ----
        //
        // 必须排在 `rest.length == 2` 的兜底之前：否则
        // `/knowledge/k007/revisions` 会被当成 kid="k007" 的一次普通读取。
        if (rest.length >= 4 &&
            rest[2] == 'revisions' &&
            rest[3] == 'diff' &&
            m == 'GET') {
          final kid = Uri.decodeComponent(rest[1]);
          final a = req.uri.queryParameters['a'] ?? '';
          final b = req.uri.queryParameters['b'] ?? '';
          final oldText = a.isEmpty ? '' : (kb.revisionText(a) ?? '');
          final newText =
              b.isEmpty ? kb.readText(pid, kid) : (kb.revisionText(b) ?? '');
          return {'ok': true, 'lines': diffLines(oldText, newText)};
        }
        if (rest.length >= 3 && rest[2] == 'revisions' && m == 'GET') {
          final kid = Uri.decodeComponent(rest[1]);
          if (rest.length == 3) {
            return {
              'ok': true,
              'revisions': [for (final r in kb.history(pid, kid)) r.toJson()],
            };
          }
          final rev = Uri.decodeComponent(rest[3]);
          final text = kb.revisionText(rev);
          if (text == null) throw ApiError(404, '版本不存在');
          return {'ok': true, 'rev': rev, 'text': text};
        }
        if (rest.length == 3 && rest[2] == 'restore' && m == 'POST') {
          final kid = Uri.decodeComponent(rest[1]);
          final body = await _json(req);
          final rev = _requireString(body, 'rev', required: true);
          final ok =
              KnowledgeBase(store, actor: 'ui.restore').restore(pid, kid, rev);
          if (!ok) throw ApiError(404, '版本不存在或恢复失败');
          return {'ok': true};
        }

        if (rest.length == 2 && (m == 'GET' || m == 'DELETE')) {
          final kid = Uri.decodeComponent(rest[1]);
          if (m == 'DELETE') {
            if (!kb.removeDoc(pid, kid)) throw ApiError(404, '文档不存在');
            return {'ok': true};
          }
          final doc = kb.listDocs(pid).where((d) => d.id == kid).firstOrNull;
          if (doc == null) throw ApiError(404, '文档不存在');
          return {'doc': doc.toJson(), 'text': kb.readText(pid, kid)};
        }
      }

      // `/knowledge-block` 走的是另一条路径（前端就是这个名字）
      if (rest.length == 1 && rest[0] == 'knowledge-block' && m == 'GET') {
        _require(pid);
        final kb = KnowledgeBase(store);
        final docs = kb.alwaysDocs(pid);
        final buf = StringBuffer();
        for (final d in docs) {
          buf
            ..writeln('## ${d.title}')
            ..writeln(kb.readText(pid, d.id));
        }
        return {'text': buf.toString().trim(), 'docs': docs.length};
      }

      // ------------------------------------------------------------ 技能包
      // 技能是**项目资产**（放在书目录里），不是应用配置 —— 与 Python 版一致。
      if (rest.isNotEmpty && rest[0] == 'skills') {
        _require(pid);
        final sk = SkillStore(store);

        if (rest.length == 1 && m == 'GET') {
          // 与知识库同理：老书先补一次，否则技能页永远是空的，
          // 用户会以为「十套规范」这个功能不存在。
          try {
            BuiltinKit(store).ensureIfMissing(pid);
          } catch (_) {}
          return {'skills': [for (final s in sk.list(pid)) s.toJson()]};
        }
        if (rest.length == 2 && rest[1] == 'import' && m == 'POST') {
          final body = await _json(req);
          final content = _requireString(body, 'content');
          final path = _requireString(body, 'path');
          final autoLoad = body['auto_load'] == true;
          if (content.trim().isEmpty && path.trim().isEmpty) {
            throw ApiError(400, '要么给路径，要么给 SKILL.md 内容');
          }
          try {
            final meta = sk.install(pid: pid,
                markdown: content.trim().isEmpty ? null : content,
                path: content.trim().isEmpty ? path : null,
                autoLoad: autoLoad);
            return {'ok': true, 'skill': meta.toJson()};
          } on SkillError catch (e) {
            throw ApiError(400, e.message);
          } on ZipError catch (e) {
            throw ApiError(400, e.message);
          }
        }
        if (rest.length == 2 && m == 'GET') {
          final slug = Uri.decodeComponent(rest[1]);
          final meta = sk.get(pid, slug);
          if (meta == null) throw ApiError(404, '技能包不存在');
          return {
            'skill': meta.toJson(),
            'files': sk.filesOf(pid, slug),
            'content': sk.readFile(pid, slug, 'SKILL.md'),
          };
        }
        if (rest.length == 2 && m == 'PUT') {
          final slug = Uri.decodeComponent(rest[1]);
          final body = await _json(req);
          try {
            final meta = sk.setFlags(pid, slug,
                enabled: body['enabled'] is bool ? body['enabled'] as bool : null,
                autoLoad:
                    body['auto_load'] is bool ? body['auto_load'] as bool : null);
            return {'ok': true, 'skill': meta.toJson()};
          } on SkillError catch (e) {
            throw ApiError(404, e.message);
          }
        }
        if (rest.length == 2 && m == 'DELETE') {
          if (!sk.remove(pid, Uri.decodeComponent(rest[1]))) {
            throw ApiError(404, '技能包不存在');
          }
          return {'ok': true};
        }
        if (rest.length == 3 && rest[2] == 'file' && m == 'GET') {
          final slug = Uri.decodeComponent(rest[1]);
          final rel = req.uri.queryParameters['path'] ?? 'SKILL.md';
          try {
            return {'path': rel, 'content': sk.readFile(pid, slug, rel)};
          } on SkillError catch (e) {
            throw ApiError(400, e.message);
          }
        }
        if (rest.length == 3 && rest[2] == 'reload' && m == 'POST') {
          final slug = Uri.decodeComponent(rest[1]);
          final meta = sk.get(pid, slug);
          if (meta == null) throw ApiError(404, '技能包不存在');
          // 重新读一遍 SKILL.md：用户可能手改了文件
          final text = sk.readFile(pid, slug, 'SKILL.md');
          final refreshed = sk.install(pid: pid, markdown: text,
              autoLoad: meta.autoLoad);
          return {'ok': true, 'skill': refreshed.toJson()};
        }
      }
      if (rest.length == 1 && rest[0] == 'skills-preview' && m == 'GET') {
        _require(pid);
        final sk = SkillStore(store);
        return {
          'skills': [
            for (final s in sk.list(pid))
              if (s.enabled) {...s.toJson(), 'brief': s.brief},
          ],
          'auto_load': [for (final s in sk.autoLoaded(pid)) s.slug],
        };
      }

      // ------------------------------------------------------------ 轨迹
      if (rest.isNotEmpty && rest[0] == 'traces') {
        // 轨迹就在项目的 `agent/runs` 下（`AgentRuns` 写的，一次运行一个 .jsonl）。
        //
        // 原来这里读 `<home>/traces/<pid>` —— 那个目录**没有任何写入方**，
        // 所以「运行轨迹」永远显示暂无，而真实记录一直躺在 agent/runs 里。
        //
        // 第二轮修（2026-11-15）：只剩「文件名 + 字节数」也不够 —— 面板照着
        // `steps / total_in / total_out / elapsed_ms` 读，四个字段全缺，
        // 于是每行都是 `null 步 null↑null↓ 0s`。摘要与事件翻译现在归
        // `AgentRuns.summarize / events`，两边共用一套口径。
        final runs = AgentRuns(store, pid);
        if (rest.length == 1 && m == 'GET') {
          final dir = Directory(joinPath([store.root, pid, 'agent', 'runs']));
          final limit =
              int.tryParse(req.uri.queryParameters['limit'] ?? '') ?? 20;
          final files = dir.existsSync()
              ? dir
                  .listSync()
                  .whereType<File>()
                  .where((f) => f.path.endsWith('.jsonl'))
                  .toList()
              : <File>[];
          files.sort((a, b) => b.path.compareTo(a.path));
          // 账本一次读全，复用给每个 run —— 老 run 的 done 行没有 usage，
          // 只能按时间窗从账本里回填 token。
          final usageRows = usage.all(bookId: pid);
          final list = [
            for (final f in files.take(limit.clamp(1, 200)))
              runs.summarize(
                  f.path.split(RegExp(r'[\\/]')).last.replaceAll('.jsonl', ''),
                  usageRows: usageRows),
          ];
          return {'runs': list, 'traces': list};
        }
        if (rest.length == 2 && m == 'GET') {
          final f = File(joinPath(
              [store.root, pid, 'agent', 'runs', '${rest[1]}.jsonl']));
          if (!f.existsSync()) throw ApiError(404, '轨迹不存在');
          // 面板要的是 step/end；原始行只在显式 `?raw=1` 时给 ——
          // 一次详情动辄几千行、几 MB，默认带上只会拖慢那个抽屉。
          final wantRaw = req.uri.queryParameters['raw'] == '1';
          List<Object?> raw = const [];
          if (wantRaw) {
            raw = <Object?>[];
            for (final line in f.readAsLinesSync()) {
              if (line.trim().isEmpty) continue;
              try {
                raw.add(jsonDecode(line));
              } catch (_) {
                // 半行（断电）跳过
              }
            }
          }
          return {
            'events': runs.events(rest[1], usageRows: usage.all(bookId: pid)),
            if (wantRaw) 'raw': raw,
          };
        }
      }
    }

    // ---------------------------------------------------------------- JetHub 面板
    // 宿主（node）是外部程序，但**我们这边全 Dart**：直接说它的 RPC 协议。
    if (path.startsWith('/v1/jethub/')) {
      final sub = path.substring('/v1/jethub/'.length);
      final service = _jethub;

      // ---- 没有 node 宿主的平台（手机）：降级成「本地账号」，而不是报错 ----
      //
      // 宿主是外部 node 程序，手机上跑不起来。以前这四条路由全走宿主，
      // 手机一调就 500，界面只好整段短路成「这一页在手机上不可用」。
      // 现在：渠道与账号按**本地凭据文件**给真数据，签到/积分这类真的做不了的
      // 才明确说"需要宿主"，而不是把整页砍掉。
      if (_dartJethub && sub == 'channels' && m == 'GET') {
        final local = _jethubLogin.localAccounts();
        return {
          'ok': true,
          'local': true,
          // **列出全部渠道**，不是只列 Dart 能登录的那两个。
          // 以前这里只遍历 `dartLoginChannels`，手机上永远只有 CodeBuddy 一条，
          // 看起来像"渠道被砍了"；实际是渠道表有 14 个，只是其中大部分
          // 的登录协议在 node 宿主里。列表照常给全，能不能登用 login_supported 标。
          'channels': [
            for (final ch in channelLabels.keys)
              {
                'id': ch,
                'label': channelLabels[ch] ?? ch,
                'accounts': local.where((a) => a['channel'] == ch).length,
                'enabled_accounts': local.where((a) => a['channel'] == ch).length,
                'models': 0,
                'disabled_models': 0,
                'closed': false,
                'excluded': false,
                'login_supported': dartLoginChannels.contains(ch),
                'local': true,
              },
          ],
          'models': 0,
          'accounts': local.length,
        };
      }
      if (_dartJethub && sub == 'accounts' && m == 'GET') {
        final channel = req.uri.queryParameters['channel'] ?? '';
        final all = _jethubLogin.localAccounts();
        return {
          'ok': true,
          'local': true,
          'accounts': channel.isEmpty
              ? all
              : [for (final a in all) if (a['channel'] == channel) a],
        };
      }
      if (_dartJethub && sub == 'summary' && m == 'GET') {
        final local = _jethubLogin.localAccounts();
        return {
          'ok': true,
          'local': true,
          'channels': channelLabels.length,
          'accounts': {'total': local.length, 'backup': 0},
          'catalog': {'models': 0, 'declared': 0, 'channels': dartLoginChannels.length},
          'auto_checkin': false,
        };
      }

      if (sub == 'summary' && m == 'GET') return service.summary();
      if (sub == 'overview' && m == 'GET') return service.overview();
      if (sub == 'channels' && m == 'GET') {
        return service.channels(
            credits: req.uri.queryParameters['with_credits'] == '1');
      }
      if (sub == 'accounts' && m == 'GET') {
        final channel = req.uri.queryParameters['channel'] ?? '';
        if (channel.isEmpty) throw ApiError(400, '缺少 channel');
        final withCredits = req.uri.queryParameters['credits'] == '1';
        return service.accounts(channel,
            credits: withCredits,
            // 顺手当基线：不然"第一次调用"永远记不上账
            onBalances: withCredits ? (rows) => ledger.seed(channel, rows) : null);
      }
      if (sub == 'account/create' && m == 'POST') {
        final body = await _json(req);
        final channel = _requireString(body, 'channel', required: true);
        // 手机上没有 node 宿主：登录换成本地 Dart 实现（buddy / workbuddy）。
        // 其他渠道仍回落到宿主，让界面拿到那句「不支持浏览器登录」而不是超时。
        if (_dartJethub && _jethubLogin.supports(channel)) {
          return _jethubLogin.start(channel);
        }
        return service.accountCreate(channel);
      }
      if (sub == 'login/poll' && m == 'POST') {
        final body = await _json(req);
        final channel = _requireString(body, 'channel', required: true);
        final accountId = _requireString(body, 'account_id', required: true);
        if (_dartJethub) return _jethubLogin.poll(channel, accountId);
        return service.loginPoll(channel, accountId);
      }
      if (sub == 'account/delete' && m == 'POST') {
        final body = await _json(req);
        return service.accountDelete(_requireString(body, 'channel', required: true),
            _requireString(body, 'account_id', required: true));
      }
      if (sub == 'backup/export' && m == 'POST') {
        return service.backupExport(joinPath([Paths.home, 'backups']));
      }
      if (sub == 'checkin' && m == 'POST') {
        final body = await _json(req);
        final channel = _requireString(body, 'channel');
        final grow = body['grow'] == true;
        final targets = channel.isNotEmpty
            ? [channel]
            : (await service.channels())['channels'] is List
                ? [
                    for (final c in ((await service.channels())['channels'] as List))
                      if (c is Map && (c['accounts'] as int) > 0) '${c['id']}'
                  ]
                : <String>[];
        final jobId = 'ck-${DateTime.now().microsecondsSinceEpoch}';
        final mode = grow ? 'grow' : 'claim';
        _checkinJobs[jobId] = {
          'job_id': jobId,
          'state': 'running',
          'mode': grow ? 'grow' : 'claim',
          'channels': targets,
          'claimed': 0,
          'results': <Object>[],
          'started': DateTime.now().millisecondsSinceEpoch,
        };
        // 后台跑：成长任务单账号 90–270s，不能拿请求干等
        unawaited(service
            .checkin(channel: channel, grow: grow, channelsIfAll: targets)
            .then((v) {
          final job = _checkinJobs[jobId]!;
          job['state'] = 'done';
          job['claimed'] = v['claimed'];
          job['results'] = v['results'];
        }).catchError((Object e) {
          final job = _checkinJobs[jobId]!;
          job['state'] = 'error';
          job['error'] = '$e';
        }));
        return {
          'ok': true,
          'job_id': jobId,
          'state': 'running',
          'mode': mode,
          'channels': targets,
          'expected_seconds': grow ? 90 * targets.length : 3,
        };
      }
      if (sub.startsWith('checkin/') && m == 'GET') {
        final job = _checkinJobs[sub.substring('checkin/'.length)];
        if (job == null) throw ApiError(404, '签到任务不存在（引擎重启过）');
        return {
          ...job,
          'ok': job['state'] != 'error',
          'elapsed_ms': DateTime.now().millisecondsSinceEpoch -
              (job['started'] as int),
        };
      }
      throw ApiError(501, 'JetHub 接口未实现：$sub');
    }

    if (path == '/v1/credits/ledger' && m == 'GET') {
      final q = req.uri.queryParameters;
      return ledger.page(
        channel: q['channel'] ?? '',
        accountId: q['account_id'] ?? '',
        limit: int.tryParse(q['limit'] ?? '') ?? 20,
        includePool: q['include_pool'] != '0',
      );
    }
    if (path.startsWith('/v1/credits/run/') && m == 'GET') {
      final id = int.tryParse(path.substring('/v1/credits/run/'.length)) ?? 0;
      final entry = ledger.forRun(id);
      return {
        'ok': true,
        'pending': entry == null,
        'used': entry?['used'],
        'entry': entry,
      };
    }

    if (path == '/v1/agents/write') {
      throw ApiError(410, '多 Agent 流水线已移除：单 Agent（/v1/agent/run）已经覆盖同样的活，'
          '流水线是并行多花一遍 token 换来一点点节奏差异。');
    }
    return null;
  }

  // ---------------------------------------------------------------- 内部实现

  Map<String, Object?> _planOf(Chapter ch) => {
        'chapter_id': ch.id,
        'pov': ch.pov,
        'summary': ch.summary,
        'beats': ch.beats,
        'cast': ch.cast,
        'debts': ch.debts,
      };

  Map<String, Object?> _renameProject(String pid, String title) {
    final project = store.get(pid);
    if (project == null) throw ApiError(404, '项目不存在');
    final target = slugify(title);
    var newId = pid;
    if (target != pid) {
      final to = Directory(joinPath([store.root, target]));
      if (!to.existsSync()) {
        try {
          Directory(joinPath([store.root, pid])).renameSync(to.path);
          newId = target;
        } on FileSystemException {
          // 改不了目录就只改标题（书名给人看，目录名给系统看）
        }
      }
    }
    final moved = store.get(newId);
    if (moved == null) throw ApiError(500, '改名后读不到这本书');
    moved.title = title;
    store.save(moved);
    return moved.toJson();
  }

  Map<String, Object?> _export(String pid, String format) {
    final project = store.get(pid)!;
    final dir = Directory(joinPath([Paths.home, 'exports']))..createSync(recursive: true);

    // EPUB 是真打包（zip + OPF + nav），不是把 Markdown 改个后缀。
    // 以前这里走下面那条 else 分支，导出的 .epub 用阅读器打开是空白。
    if (format == 'epub') {
      final contents = {
        for (final c in project.ordered()) c.id: store.readChapter(pid, c.id)
      };
      final bytes = buildEpub(project, contents,
          bookDir: joinPath([store.root, pid]));
      final file = File(joinPath([dir.path, '$pid.epub']))
        ..writeAsBytesSync(bytes, flush: true);
      return {
        'ok': true,
        'path': file.path,
        'bytes': bytes.length,
        'chapters': project.chapters.length,
        'format': 'epub',
      };
    }

    final buf = StringBuffer();
    if (format == 'txt') {
      for (final c in project.ordered()) {
        buf
          ..writeln(c.display)
          ..writeln()
          ..writeln(store.readChapter(pid, c.id))
          ..writeln();
      }
    } else {
      buf
        ..writeln('# ${project.title}')
        ..writeln();
      if (project.premise.isNotEmpty) {
        buf
          ..writeln('> ${project.premise}')
          ..writeln();
      }
      for (final c in project.ordered()) {
        buf
          ..writeln('## ${c.display}')
          ..writeln()
          ..writeln(store.readChapter(pid, c.id))
          ..writeln();
      }
    }
    final file = File(joinPath([dir.path, '$pid.$format']))
      ..writeAsStringSync(buf.toString(), flush: true);
    return {
      'ok': true,
      'path': file.path,
      'bytes': file.lengthSync(),
      'chapters': project.chapters.length,
    };
  }

  Map<String, Object?> _find(String pid, String q, int limit) {
    final project = store.get(pid)!;
    final hits = <Map<String, Object?>>[];
    for (final c in project.ordered()) {
      final text = store.readChapter(pid, c.id);
      var pos = text.indexOf(q);
      while (pos >= 0 && hits.length < limit) {
        final from = pos - 60 < 0 ? 0 : pos - 60;
        final to = (pos + q.length + 60).clamp(0, text.length);
        hits.add({
          'chapter_id': c.id,
          'title': c.display,
          'index': pos,
          'snippet': text.substring(from, to).replaceAll('\n', ' '),
        });
        pos = text.indexOf(q, pos + q.length);
      }
      if (hits.length >= limit) break;
    }
    return {'ok': true, 'total': hits.length, 'hits': hits};
  }

  Map<String, Object?> _integrity(String pid) {
    final project = store.get(pid)!;
    final issues = <Map<String, Object?>>[];
    final dir = Directory(joinPath([store.root, pid, 'chapters']));
    final files = dir.existsSync()
        ? dir.listSync().whereType<File>().where((f) => f.path.endsWith('.md')).toList()
        : <File>[];
    for (final f in files) {
      final cid = f.path.split(RegExp(r'[\\/]')).last.replaceAll('.md', '');
      final ch = project.chapter(cid);
      if (ch == null) {
        issues.add({'kind': 'orphan', 'chapter_id': cid, 'detail': '磁盘有正文，目录里没这一章'});
        continue;
      }
      final text = store.readChapter(pid, cid);
      if (text.trim().isEmpty) {
        issues.add({'kind': 'empty', 'chapter_id': cid, 'detail': '正文为空'});
      } else if (ch.contentHash.isNotEmpty && ch.contentHash != contentHash(text)) {
        issues.add({'kind': 'hash', 'chapter_id': cid, 'detail': '正文被改过，索引里的指纹过期'});
      }
    }
    for (final c in project.chapters) {
      if (!File(joinPath([dir.path, '${c.id}.md'])).existsSync()) {
        issues.add({'kind': 'missing', 'chapter_id': c.id, 'detail': '章节在目录里，正文文件丢了'});
      }
    }
    return {'ok': issues.isEmpty, 'issues': issues, 'chapters': project.chapters.length};
  }

  Future<String> _buildBible(Project project) async {
    final buf = StringBuffer()..writeln('书名：${project.title}');
    if (project.premise.isNotEmpty) buf.writeln('前提：${project.premise}');
    if (project.logline.isNotEmpty) buf.writeln('进展：${project.logline}');
    for (final c in project.characters) {
      buf.writeln('角色：${c.name}（${c.role}）${c.desc}');
    }
    for (final f in project.facts.take(40)) {
      buf.writeln('事实：${f.key} = ${f.value}');
    }
    final (reply, _, _) = await llm.call(
      messages: [
        {
          'role': 'system',
          'content': '你是长篇小说的设定编辑。把下面零散素材整理成「设定圣经」：'
              '人物（身份/性格/说话方式）、地点、已确立事实、时间线。用 Markdown，'
              '不要编造素材里没有的内容。',
        },
        {'role': 'user', 'content': buf.toString()},
      ],
      purpose: 'bible',
      bookId: project.id,
      temperature: 0.3,
    );
    return reply.content;
  }

  Future<Object?> _summarize(Project project, Chapter ch, String pid) async {
    final text = store.readChapter(pid, ch.id);
    if (text.trim().isEmpty) return {'ok': true, 'summary': ''};
    final (reply, _, _) = await llm.call(
      messages: [
        {'role': 'system', 'content': '用不超过 80 字概括这一章发生了什么，只输出概括。'},
        {'role': 'user', 'content': text.length > 6000 ? text.substring(0, 6000) : text},
      ],
      purpose: 'summary',
      bookId: pid,
      temperature: 0.3,
    );
    final summary = reply.content.trim();
    store.setSummary(pid, ch.id, summary);
    return {'ok': true, 'summary': summary};
  }

  Future<Object?> _review(Project project, Chapter ch, String pid) async {
    final text = store.readChapter(pid, ch.id);
    final (reply, _, _) = await llm.call(
      messages: [
        {
          'role': 'system',
          'content': '你是小说编辑。指出这一章的问题：节奏、重复、视角、与设定矛盾。'
              '用条目回答，每条不超过 40 字。',
        },
        {'role': 'user', 'content': text.length > 8000 ? text.substring(0, 8000) : text},
      ],
      purpose: 'review',
      bookId: pid,
      temperature: 0.4,
    );
    return {'ok': true, 'review': reply.content};
  }

  Future<Object?> _rewrite(Project project, Chapter ch, String pid,
      String instruction, String selection) async {
    final base = selection.trim().isEmpty ? store.readChapter(pid, ch.id) : selection;
    if (base.trim().isEmpty) throw ApiError(400, '没有可改写的内容');
    final (reply, _, _) = await llm.call(
      messages: [
        {
          'role': 'system',
          'content': '你是中文小说编辑。按要求改写给定片段，只输出改写后的正文，'
              '保持人称与语气，不要解释。',
        },
        {
          'role': 'user',
          'content': '要求：${instruction.isEmpty ? '更紧凑一些' : instruction}\n\n$base',
        },
      ],
      purpose: 'rewrite',
      bookId: pid,
      temperature: 0.6,
    );
    return {'ok': true, 'text': reply.content};
  }

  Future<Object?> _planNext(Project project, Chapter ch, String instruction) async {
    final pack = assemble(project,
        chapterId: ch.id,
        chapterText: store.readChapter(project.id, ch.id),
        instruction: instruction);
    final (reply, _, _) = await llm.call(
      messages: [
        {'role': 'system', 'content': '给出下一段的情节计划：3-5 条要点，每条一行，不要写正文。'},
        {'role': 'user', 'content': pack.userText},
      ],
      purpose: 'continue.plan',
      bookId: project.id,
      temperature: 0.5,
    );
    return {'ok': true, 'plan': reply.content};
  }

  Future<void> _continueWrite(HttpRequest req, Project project, Chapter ch,
      String instruction) async {
    final pack = assemble(project,
        chapterId: ch.id,
        chapterText: store.readChapter(project.id, ch.id),
        instruction: instruction);
    final res = req.response;
    res.statusCode = 200;
    res.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    res.headers.set('cache-control', 'no-cache');
    final token = CancelToken();
    var closed = false;
    unawaited(res.done.then((_) {
      closed = true;
      token.cancel('客户端断开');
    }));
    void frame(Map<String, Object?> payload) {
      if (closed) return;
      res.add(utf8.encode('data: ${jsonEncode(payload)}\n\n'));
    }

    try {
      await for (final d in llm.stream(
        messages: [
          {'role': 'system', 'content': '${pack.system}\n\n${pack.userText}'},
          {'role': 'user', 'content': instruction.isEmpty ? '接着写下去。' : instruction},
        ],
        purpose: 'continue.write',
        bookId: project.id,
        cancel: token,
      )) {
        if (closed) break;
        if (d.text.isNotEmpty) frame({'type': 'delta', 'content': d.text});
        if (d.reply != null) {
          frame({
            'type': 'done',
            'content': d.reply!.content,
            'usage': d.reply!.usage.toJson(),
          });
        }
        if (d.error != null) frame({'type': 'error', 'message': d.error!.message});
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

  static String _or(String v, String fallback) => v.isEmpty ? fallback : v;
}

// ---------------------------------------------------------------- 顶层小工具

/// 全程复用一个客户端：宿主每条新连接都要重新握手，复用能省掉那次延迟。
final JethubService _jethub = JethubService(JethubClient());

/// 纯 Dart 登录（Android / iOS 没有 node 宿主时用）。
///
/// 宿主的 `account.create` / `login.poll` 是 node 进程里的实现，手机上没有它；
/// 但登录本身只是三个 HTTP 请求，Dart 直接做，凭据照样落进同一份
/// `credentials.yaml` —— 网关（8472）读的就是那份。
final JethubLogin _jethubLogin = JethubLogin();

/// 什么时候走 Dart 登录：没有 node 宿主的平台上。
bool get _dartJethub => Platform.isAndroid || Platform.isIOS;

/// 签到任务表。只留最近 8 条，够界面轮询用了。
final Map<String, Map<String, Object?>> _checkinJobs = {};

/// 书库的文件树。只到两层、最多 500 条 —— 界面那个面板是用来"找书"的，
/// 不是文件管理器；再多就得改成按需展开。
List<Map<String, Object?>> _workspaceTree(String root) {
  final dir = Directory(root);
  if (!dir.existsSync()) return const [];
  final out = <Map<String, Object?>>[];
  void walk(Directory d, int depth) {
    if (depth > 2 || out.length >= 500) return;
    for (final e in d.listSync(followLinks: false)) {
      if (out.length >= 500) return;
      final name = e.path.split(RegExp(r'[\\/]')).last;
      if (name.startsWith('.')) continue;
      if (e is File) {
        out.add({'path': e.path, 'name': name, 'size': e.lengthSync()});
      } else if (e is Directory) {
        out.add({'path': e.path, 'name': name, 'kind': 'dir', 'size': 0});
        walk(e, depth + 1);
      }
    }
  }

  walk(dir, 0);
  return out;
}

String providerLabel(String id) =>
    const {
      'jethub': 'JetHub 网关',
      'codebuddy': 'CodeBuddy（直连）',
      'deepseek': 'DeepSeek',
      'moonshot': '月之暗面',
      'zhipu': '智谱',
      'siliconflow': '硅基流动',
      'openrouter': 'OpenRouter',
      'openai': 'OpenAI',
      'anthropic': 'Anthropic',
      'gemini': 'Gemini',
    }[id] ??
    id;

/// 向上游要模型清单。网关的模型名通常带前缀且不可猜，只能拉一次。
Future<Map<String, Object?>> _remoteModels(String baseUrl, String key) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final base = baseUrl.replaceFirst(RegExp(r'/+$'), '');
    final req = await client.getUrl(Uri.parse('$base/models'));
    if (key.isNotEmpty) req.headers.set('authorization', 'Bearer $key');
    // opencode 的会话头不只管 chat：`/models` 走同一条路由，缺了会被
    // 400 MissingSessionID 挡回来（少一个头，界面上就变成"上游抓不到模型"）。
    // 和 chat 共用同一个会话桶，别另起一个 —— 上游按会话记路由与缓存。
    if (base.contains('opencode.ai')) {
      openCodeHeaders(scope: 'purpose:models').forEach(req.headers.set);
    }
    final resp = await req.close();
    final text = await utf8.decoder.bind(resp).join();
    if (resp.statusCode >= 400) {
      throw ApiError(502,
          '上游返回 ${resp.statusCode}：${text.length > 120 ? text.substring(0, 120) : text}');
    }
    final v = jsonDecode(text);
    final raw = v is Map ? (v['data'] ?? v['models']) : v;
    final list = raw is List ? raw : const [];
    return {
      'ok': true,
      'count': list.length,
      'models': [
        for (final m in list)
          if (m is Map)
            {
              'id': '${m['id'] ?? ''}',
              'owned_by': '${m['owned_by'] ?? m['provider'] ?? ''}',
            }
      ],
    };
  } on ApiError {
    rethrow;
  } catch (e) {
    // 网络层异常（DNS、代理、超时）要变成可读的一句话，不能冒成 500「引擎内部错误」
    throw ApiError(502, '连不上上游：$e');
  } finally {
    client.close(force: true);
  }
}

/// 书库体检：对账「盘上有什么」vs「book.json 里记了什么」。
///
/// **只报不改**。孤儿正文可能是用户自己放进去的，删之前必须让人看一眼。
Map<String, Object?> _integrityScan(StoreApi store) {
  final issues = <Map<String, Object?>>[];
  final dir = Directory(store.root);
  if (!dir.existsSync()) {
    return {'ok': true, 'books': 0, 'chapters': 0, 'issues': issues, 'issue_count': 0};
  }
  var books = 0;
  var chapters = 0;
  for (final e in dir.listSync()) {
    if (e is! Directory) continue;
    final pid = e.path.replaceAll('\\', '/').split('/').last;
    final bookFile = File(joinPath([e.path, 'book.json']));
    final v1File = File(joinPath([e.path, 'project.json']));
    final chaptersDir = Directory(joinPath([e.path, 'chapters']));

    if (!bookFile.existsSync() && !v1File.existsSync()) {
      if (chaptersDir.existsSync() && chaptersDir.listSync().isNotEmpty) {
        issues.add({
          'kind': 'orphan_dir',
          'book': pid,
          'detail': '有正文但没有 book.json',
        });
      }
      continue;
    }

    final p = store.get(pid);
    if (p == null) {
      issues.add({'kind': 'bad_book', 'book': pid, 'detail': 'book.json 解析不出来'});
      continue;
    }
    books++;

    final known = <String>{};
    for (final c in p.chapters) {
      chapters++;
      // 双格式：老书 .md、新书 .xml，体检不能只认一种，否则新书全被报"正文丢失"
      final md = File(joinPath([e.path, 'chapters', '${c.id}.md']));
      final xml = File(joinPath([e.path, 'chapters', '${c.id}.xml']));
      known.add('${c.id}.md');
      known.add('${c.id}.xml');
      if (!md.existsSync() && !xml.existsSync()) {
        issues.add({
          'kind': 'missing_chapter',
          'book': pid,
          'chapter': c.id,
          'detail': '目录里记了「${c.title}」，但盘上没有正文',
        });
      }
    }
    if (chaptersDir.existsSync()) {
      for (final f in chaptersDir.listSync()) {
        if (f is! File) continue;
        final name = f.path.replaceAll('\\', '/').split('/').last;
        final isDoc = name.endsWith('.md') || name.endsWith('.xml');
        if (!isDoc || known.contains(name)) continue;
        issues.add({
          'kind': 'orphan_chapter',
          'book': pid,
          'file': name,
          'detail': '盘上有这篇正文，但目录里没登记',
        });
      }
    }
  }
  return {
    'ok': true,
    'books': books,
    'chapters': chapters,
    'issues': issues,
    'issue_count': issues.length,
  };
}

/// 修复里**只做确定性的一件**：book.json 坏了、但有 `.bak`，就恢复。
/// 其余问题（孤儿正文、缺章）只报不猜 —— 猜错一次就是丢稿子。
Map<String, Object?> _integrityRepair(StoreApi store) {
  final fixed = <Map<String, Object?>>[];
  final dir = Directory(store.root);
  if (dir.existsSync()) {
    for (final e in dir.listSync()) {
      if (e is! Directory) continue;
      final book = File(joinPath([e.path, 'book.json']));
      if (!book.existsSync()) continue;
      var broken = false;
      try {
        jsonDecode(textio.readText(book));
      } catch (_) {
        broken = true;
      }
      if (!broken) continue;
      final bak = File('${book.path}.bak');
      if (bak.existsSync()) {
        bak.copySync(book.path);
        fixed.add({
          'kind': 'restored_bak',
          'book': e.path.replaceAll('\\', '/').split('/').last,
        });
      }
    }
  }
  return {'ok': true, 'fixed': fixed, 'fixed_count': fixed.length};
}

/// 工作区文件：路径一律当**相对书库根**解析，并挡掉穿越。
File _wsFile(String root, String rel) {
  final clean = rel.replaceAll('\\', '/').trim();
  if (clean.isEmpty) throw ApiError(400, '路径不能为空');
  if (clean.startsWith('/') || clean.contains('..') || clean.contains(':')) {
    throw ApiError(400, '非法路径：$rel');
  }
  return File(joinPath([root, clean]));
}

/// 导入预览里那一行摘要：正文第一行，最多 50 字。
String _firstLine(String body) {
  final first = body.trim().split('\n').first.trim();
  return first.length > 50 ? first.substring(0, 50) : first;
}

/// `门后.txt` → `门后`。导入时不填书名就用文件名。
String _stem(String file) {
  final i = file.lastIndexOf('.');
  final base = i > 0 ? file.substring(0, i) : file;
  return base.trim().isEmpty ? '未命名' : base.trim();
}

/// 路径段解码，且**容忍裸 `%`**。
///
/// 模型 id / 项目名都是用户填的，`Uri.decodeComponent` 碰到非法转义会直接抛
/// FormatException —— 那会变成 500，把人从「配置对不对」带到「引擎坏了」。
String _dec(String s) {
  if (!s.contains('%')) return s;
  try {
    return Uri.decodeComponent(s);
  } catch (_) {
    return s;
  }
}
