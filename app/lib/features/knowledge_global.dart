import '../core/agent_debug.dart';
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import '../widgets/md_text.dart';

/// 全局共享知识库。
///
/// 两条铁律（来自设计）：
/// 1. **读不要授权**——随时打开就能看。
/// 2. **写必须逐次授权**——引擎只给 `prepare` 出一张一次性票，
///    真正的落库是 `commit`，而 commit 只有这个界面会调。
///    Agent 的工具没有这条路，所以它想往公共区写东西时只能来问你。
class GlobalKnowledgeDialog extends StatefulWidget {
  const GlobalKnowledgeDialog({super.key, required this.state});

  final AppState state;

  @override
  State<GlobalKnowledgeDialog> createState() => _GlobalKnowledgeDialogState();
}

class _GlobalKnowledgeDialogState extends State<GlobalKnowledgeDialog> {
  List<Map<String, dynamic>> _docs = const [];
  bool _loading = true;
  String? _error;
  String? _openId;
  String? _openText;
  bool _busy = false;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final list = await s.client.globalKnowledge();
      if (!mounted) return;
      setState(() {
        _docs = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _open(Map<String, dynamic> d) async {
    final id = '${d['id']}';
    if (_openId == id) {
      setState(() {
        _openId = null;
        _openText = null;
      });
      return;
    }
    setState(() {
      _openId = id;
      _openText = null;
    });
    try {
      final text = await s.client.globalKnowledgeText(id);
      if (!mounted || _openId != id) return;
      setState(() => _openText = text);
    } catch (e) {
      if (!mounted) return;
      setState(() => _openText = '（读不到：$e）');
    }
  }

  /// 写全局（新建或编辑）：先 prepare 拿票 → 弹确认 → 用户点了才 commit。
  Future<void> _editOrCreate({Map<String, dynamic>? doc}) async {
    final editing = doc != null;
    final id = editing ? '${doc['id']}' : '';
    final title = TextEditingController(text: editing ? '${doc['title']}' : '');
    final body = TextEditingController();
    if (editing) {
      try {
        body.text = await s.client.globalKnowledgeText(id);
      } catch (e) {
        agentTrace('warn', '_editOrCreate 失败：$e');
        // 读不到就空着，用户自己重填
      }
      if (!mounted) return;
    }

    final form = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(editing ? '编辑全局资料' : '新建全局资料'),
        content: SizedBox(
          width: 560,
          height: 380,
          child: Column(
            children: [
              TextField(
                controller: title,
                autofocus: true,
                decoration: const InputDecoration(hintText: '标题，例如：通用·称谓表'),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: TextField(
                  controller: body,
                  maxLines: null,
                  expands: true,
                  textAlignVertical: TextAlignVertical.top,
                  decoration: const InputDecoration(
                      hintText: '正文（markdown）', border: OutlineInputBorder()),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('下一步：申请授权')),
        ],
      ),
    );
    if (form != true || !mounted) return;
    if (title.text.trim().isEmpty && body.text.trim().isEmpty) return;

    await _authorize(
      editing ? 'update' : 'create',
      {
        if (editing) 'id': id,
        'title': title.text.trim(),
        'text': body.text,
        'project_id': s.currentProject?.id ?? '',
      },
      title: editing ? '允许修改全局资料？' : '允许写入全局知识库？',
      warn: editing
          ? '这会**覆盖**全局库里的这一条，所有项目都会看到新版本。'
          : '写进去后**所有项目**都能读到。',
    );
  }

  Future<void> _delete(Map<String, dynamic> d) async {
    await _authorize(
      'delete',
      {
        'id': '${d['id']}',
        'title': '${d['title']}',
        'project_id': s.currentProject?.id ?? '',
      },
      title: '允许删除全局资料？',
      warn: '删掉后所有项目都读不到它了。旧内容仍在版本链里，可以从「改动记录」找回。',
    );
  }

  /// 统一的授权卡：prepare → 确认 → commit。
  ///
  /// 三种写操作都走这里，是因为「删除比写入更该被授权」——
  /// 不给删除留一条捷径。
  Future<void> _authorize(String op, Map<String, dynamic> payload,
      {required String title, required String warn}) async {
    setState(() => _busy = true);
    try {
      final prep = await s.client.prepareGlobalWrite(op, payload);
      final ticket = '${prep['ticket']}';
      final preview = (prep['preview'] as Map?) ?? const {};
      if (!mounted) return;
      setState(() => _busy = false);

      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _kv('操作',
                  switch (op) { 'create' => '新建', 'update' => '修改', 'delete' => '删除', _ => op }),
              _kv('标题', '${preview['title']}'),
              if (op != 'delete') _kv('字数', '${preview['chars']} 字'),
              _kv('发起', '${preview['from_project']}'),
              const SizedBox(height: 10),
              Text('$warn\n授权 5 分钟内有效，且只能用一次。',
                  style: ui(10.5, color: T.textFaint, height: 1.6)),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('拒绝')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true), child: const Text('允许')),
          ],
        ),
      );
      if (ok != true || !mounted) return;

      await s.client.commitGlobalWrite(ticket);
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(switch (op) {
        'create' => '已写入全局知识库',
        'update' => '已更新',
        'delete' => '已删除',
        _ => '完成',
      })));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('失败：$e')));
    }
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(width: 48, child: Text(k, style: ui(10.5, color: T.textFaint))),
            Expanded(child: Text(v, style: ui(11))),
          ],
        ),
      );

  Future<void> _showHistory(String id) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _GlobalHistory(state: s, id: id),
    );
  }

  Future<void> _showAudit() async {
    await showDialog<void>(
      context: context,
      builder: (_) => _AuditLog(state: s),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: T.surfaceAlt,
      insetPadding: const EdgeInsets.symmetric(horizontal: 80, vertical: 50),
      child: SizedBox(
        width: 720,
        height: 520,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  const Icon(Icons.public, size: 16, color: T.accent),
                  const SizedBox(width: 6),
                  Text('全局知识库', style: ui(13, weight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Text('所有项目共享 · 写入需授权', style: ui(9.5, color: T.textFaint)),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: _busy ? null : () => _editOrCreate(),
                    icon: const Icon(Icons.add, size: 15),
                    label: Text('新建', style: ui(11)),
                  ),
                  IconButton(
                    tooltip: '授权记录',
                    icon: const Icon(Icons.shield_outlined,
                        size: 16, color: T.textFaint),
                    onPressed: () => _showAudit(),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.border),
            Expanded(
              child: _loading
                  ? const Center(child: Text('读取中…'))
                  : _error != null
                      ? Center(
                          child: Text(_error!,
                              style: ui(11.5, color: T.red),
                              textAlign: TextAlign.center))
                      : _docs.isEmpty
                          ? Center(
                              child: Text('还没有共享内容。\n在任意资料的详情页点「共享到全局」，或在这里新建。',
                                  textAlign: TextAlign.center,
                                  style: ui(11.5, color: T.textFaint, height: 1.7)))
                          : ListView.builder(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              itemCount: _docs.length,
                              itemBuilder: (_, i) => _row(_docs[i]),
                            ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(Map<String, dynamic> d) {
    final id = '${d['id']}';
    final own = '${d['origin']}' == 'own';
    final project = '${d['project'] ?? ''}';
    final open = _openId == id;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => _open(d),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 9, 14, 9),
            child: Row(
              children: [
                Icon(open ? Icons.expand_more : Icons.chevron_right,
                    size: 15, color: T.textFaint),
                const SizedBox(width: 4),
                Expanded(
                  child: Text('${d['title']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(11.5)),
                ),
                Text(own ? '全局自有' : '来自《$project》',
                    style: ui(9.5, color: own ? T.accent : T.blue)),
                const SizedBox(width: 8),
                Text('${d['chars']} 字', style: ui(9.5, color: T.textFaint)),
                if (own)
                  PopupMenuButton<String>(
                    tooltip: '更多',
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.more_vert,
                        size: 14, color: T.textFaint),
                    onSelected: (v) {
                      if (v == 'edit') _editOrCreate(doc: d);
                      if (v == 'history') _showHistory(id);
                      if (v == 'delete') _delete(d);
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(value: 'edit', child: Text('编辑', style: ui(11.5))),
                      PopupMenuItem(
                          value: 'history', child: Text('改动记录', style: ui(11.5))),
                      PopupMenuItem(
                          value: 'delete',
                          child: Text('删除', style: ui(11.5, color: T.red))),
                    ],
                  ),
              ],
            ),
          ),
        ),
        if (open)
          Container(
            margin: const EdgeInsets.fromLTRB(36, 0, 16, 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: T.surface,
              borderRadius: BorderRadius.circular(T.radiusSm),
              border: Border.all(color: T.inkLine),
            ),
            child: _openText == null
                ? Text('读取…', style: ui(10.5, color: T.textFaint))
                : MdText(_openText!, style: serif(12.5, height: 1.85)),
          ),
      ],
    );
  }
}

/// 全局条目的改动记录：谁、什么时候、改了多少、具体改了哪些行。
///
/// 公共区被人（或 Agent）改了一笔，比私有库更需要能翻回去看清楚 ——
/// 所以这里和私有库的历史是同一套版本链，只是 chainFile 不同。
class _GlobalHistory extends StatefulWidget {
  const _GlobalHistory({required this.state, required this.id});

  final AppState state;
  final String id;

  @override
  State<_GlobalHistory> createState() => _GlobalHistoryState();
}

class _GlobalHistoryState extends State<_GlobalHistory> {
  List<Map<String, dynamic>> _revs = const [];
  int _open = -1;
  List<String> _diff = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final list = await widget.state.client.globalKnowledgeRevisions(widget.id);
      if (!mounted) return;
      setState(() {
        _revs = list;
        _loading = false;
      });
    } catch (e) {
      agentTrace('warn', '_load 失败：$e');
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle(int i) async {
    if (_open == i) {
      setState(() {
        _open = -1;
        _diff = const [];
      });
      return;
    }
    setState(() {
      _open = i;
      _diff = const [];
    });
    final a = i + 1 < _revs.length ? '${_revs[i + 1]['rev'] ?? ''}' : '';
    final b = '${_revs[i]['rev'] ?? ''}';
    try {
      final lines = await widget.state.client
          .globalKnowledgeDiff(widget.id, a: a, b: b);
      if (!mounted || _open != i) return;
      setState(() => _diff = lines);
    } catch (e) {
      agentTrace('warn', '_toggle 失败：$e');
      if (!mounted) return;
      setState(() => _diff = const ['!读取差异失败']);
    }
  }

  String _when(double ts) {
    final t = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    final hm =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final now = DateTime.now();
    if (t.year == now.year && t.month == now.month && t.day == now.day) {
      return '今天 $hm';
    }
    return '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} $hm';
  }

  String _actor(String by) => switch (by) {
        'agent' => 'Agent',
        'ui.restore' => '回退',
        'import' => '导入',
        'ui' || '' => '你',
        _ => by,
      };

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: T.surfaceAlt,
      child: SizedBox(
        width: 620,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  Text('改动记录', style: ui(12.5, weight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Text(widget.id, style: ui(10, color: T.textFaint)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.border),
            Expanded(
              child: _loading
                  ? const Center(child: Text('读取中…'))
                  : _revs.isEmpty
                      ? Center(
                          child: Text('还没有改动记录',
                              style: ui(11.5, color: T.textFaint)))
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          itemCount: _revs.length,
                          itemBuilder: (_, i) => _row(i),
                        ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(int i) {
    final r = _revs[i];
    final ts = (r['ts'] as num?)?.toDouble() ?? 0;
    final chars = (r['chars'] as num?)?.toInt() ?? 0;
    final prev = i + 1 < _revs.length
        ? ((_revs[i + 1]['chars'] as num?)?.toInt() ?? 0)
        : null;
    final delta = prev == null ? null : chars - prev;
    final open = _open == i;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => _toggle(i),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 9, 14, 9),
            child: Row(
              children: [
                Icon(open ? Icons.expand_more : Icons.chevron_right,
                    size: 15, color: T.textFaint),
                const SizedBox(width: 4),
                SizedBox(
                    width: 92,
                    child: Text(_when(ts), style: ui(10.5, color: T.textDim))),
                SizedBox(
                    width: 60,
                    child: Text(_actor('${r['by'] ?? ''}'),
                        style: ui(10.5,
                            color: '${r['by']}'.startsWith('agent')
                                ? T.blue
                                : T.textDim))),
                Text('$chars 字', style: ui(10.5, color: T.textDim)),
                if (delta != null && delta != 0) ...[
                  const SizedBox(width: 6),
                  Text(delta > 0 ? '+$delta' : '$delta',
                      style: ui(10, color: delta > 0 ? T.green : T.red)),
                ],
              ],
            ),
          ),
        ),
        if (open)
          Container(
            margin: const EdgeInsets.fromLTRB(36, 0, 16, 10),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: T.surface,
              borderRadius: BorderRadius.circular(T.radiusSm),
              border: Border.all(color: T.inkLine),
            ),
            child: _diff.isEmpty
                ? Text('读取差异…', style: ui(10.5, color: T.textFaint))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final line in _diff)
                        Text(
                          line,
                          style: ui(10.5, height: 1.6).copyWith(
                            color: line.startsWith('+')
                                ? T.green
                                : line.startsWith('-')
                                    ? T.red
                                    : T.textDim,
                            fontFamily: 'Consolas',
                          ),
                        ),
                    ],
                  ),
          ),
      ],
    );
  }
}

/// 授权记录：谁在什么时候对全局库做了什么、结果是成功还是失败。
///
/// 全局库是公共区 —— 私有库被改坏只影响一本书，公共区被改坏影响所有书，
/// 所以这里必须有账，而且要看得到。
class _AuditLog extends StatefulWidget {
  const _AuditLog({required this.state});

  final AppState state;

  @override
  State<_AuditLog> createState() => _AuditLogState();
}

class _AuditLogState extends State<_AuditLog> {
  List<Map<String, dynamic>> _rows = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final rows = await widget.state.client.globalKnowledgeAudit();
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _loading = false;
      });
    } catch (e) {
      agentTrace('warn', '_load 失败：$e');
      if (mounted) setState(() => _loading = false);
    }
  }

  String _when(double ts) {
    final t = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    final hm =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final now = DateTime.now();
    if (t.year == now.year && t.month == now.month && t.day == now.day) {
      return '今天 $hm';
    }
    return '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} $hm';
  }

  String _op(String op) => switch (op) {
        'create' => '新建',
        'update' => '修改',
        'delete' => '删除',
        _ => op,
      };

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: T.surfaceAlt,
      child: SizedBox(
        width: 680,
        height: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  const Icon(Icons.shield_outlined, size: 16, color: T.accent),
                  const SizedBox(width: 6),
                  Text('授权记录', style: ui(12.5, weight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Text('全局库的所有写入都经过这里', style: ui(9.5, color: T.textFaint)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.border),
            Expanded(
              child: _loading
                  ? const Center(child: Text('读取中…'))
                  : _rows.isEmpty
                      ? Center(
                          child: Text('还没有写入记录',
                              style: ui(11.5, color: T.textFaint)))
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          itemCount: _rows.length,
                          itemBuilder: (_, i) {
                            final r = _rows[i];
                            final ts = (r['ts'] as num?)?.toDouble() ?? 0;
                            final ok = '${r['result']}' == 'ok';
                            return Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(16, 7, 16, 7),
                              child: Row(
                                children: [
                                  SizedBox(
                                      width: 92,
                                      child: Text(_when(ts),
                                          style: ui(10.5, color: T.textDim))),
                                  SizedBox(
                                      width: 46,
                                      child: Text(_op('${r['op']}'),
                                          style: ui(10.5, color: T.textDim))),
                                  Expanded(
                                    child: Text('${r['target']}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: ui(10.5)),
                                  ),
                                  SizedBox(
                                      width: 120,
                                      child: Text(
                                          '${r['from']}'.isEmpty
                                              ? '—'
                                              : '来自《${r['from']}》',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style:
                                              ui(9.5, color: T.textFaint))),
                                  SizedBox(
                                      width: 46,
                                      child: Text('${r['by']}',
                                          style: ui(9.5, color: T.textFaint))),
                                  const SizedBox(width: 6),
                                  Text(ok ? '成功' : '失败',
                                      style: ui(9.5,
                                          color: ok ? T.green : T.red)),
                                ],
                              ),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
    );
  }
}
