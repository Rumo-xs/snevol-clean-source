import '../core/agent_debug.dart';
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import 'm_ui.dart';

/// 知识库：这本书的资料（设定集、采访、地理志……）。
///
/// 手机上没有"导入"入口（选文件要走系统选择器，属于桌面活），
/// 但**看、开关、设常驻**必须有 —— 这些直接影响 AI 每次调用读到什么。
class KnowledgeView extends StatefulWidget {
  const KnowledgeView({super.key, required this.state});

  final AppState state;

  @override
  State<KnowledgeView> createState() => _KnowledgeViewState();
}

class _KnowledgeViewState extends State<KnowledgeView> {
  List<KnowledgeDocInfo> _docs = const [];
  List<String> _groups = const [];
  final Set<String> _collapsed = {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant KnowledgeView old) {
    super.didUpdateWidget(old);
    // 换书要重拉：知识库是按项目存的
    if (old.state.currentProject?.id != widget.state.currentProject?.id) {
      _load();
    }
  }

  Future<void> _load() async {
    final pid = widget.state.currentProject?.id;
    if (pid == null) {
      setState(() {
        _docs = const [];
        _loading = false;
      });
      return;
    }
    setState(() => _loading = true);
    try {
      final list = await widget.state.client.knowledgeDocs(pid);
      var groups = <String>[];
      try {
        final g = await widget.state.client.knowledgeGroups(pid);
        groups = [for (final n in (g['groups'] as List?) ?? const []) '$n'];
      } catch (e) {
        agentTrace('warn', '_load 失败：$e');
        groups = const [];
      }
      if (!mounted) return;
      setState(() {
        _docs = list;
        _groups = groups;
        _error = null;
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

  @override
  Widget build(BuildContext context) {
    final book = widget.state.currentProject;
    final chars = _docs.fold<int>(0, (a, d) => a + d.chars);
    return MPage(
      title: '知识库',
      subtitle: book == null
          ? '未打开书'
          : '${_docs.length} 篇 · $chars 字 · 给 AI 查的资料',
      actions: [
        IconButton(
          tooltip: '刷新',
          icon: const Icon(Icons.refresh, size: 20, color: T.textDim),
          onPressed: _load,
        ),
      ],
      child: _body(book),
    );
  }

  Widget _body(ProjectInfo? book) {
    if (book == null) {
      return const MEmpty(
        icon: Icons.library_books_outlined,
        title: '还没有打开的书',
        body: '知识库跟着书走。先去「书架」挑一本。',
      );
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_error != null) {
      return MEmpty(
        icon: Icons.error_outline,
        title: '读不到知识库',
        body: _error!,
        primaryLabel: '重试',
        onPrimary: _load,
      );
    }
    if (_docs.isEmpty) {
      return MEmpty(
        icon: Icons.library_books_outlined,
        title: '还没有资料',
        body: '知识库是给 AI 查的底稿：人物小传、地名考、行业术语都行。\n'
            '在桌面端导入 txt / md 后，这里会全部同步过来，还能单独设「常驻」——'
            '常驻的资料每次写作都会带进上下文。',
      );
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 40),
      children: _grouped(),
    );
  }

  /// 按分组铺开。组头可折叠，未分组压轴。
  List<Widget> _grouped() {
    final order = <String>[];
    for (final g in _groups) {
      if (!order.contains(g)) order.add(g);
    }
    for (final d in _docs) {
      if (d.group.isNotEmpty && !order.contains(d.group)) order.add(d.group);
    }

    final out = <Widget>[];
    for (final g in order) {
      final items = _docs.where((d) => d.group == g).toList();
      out.add(_groupHeader(g, items.length));
      if (_collapsed.contains(g)) continue;
      for (final d in items) {
        out.add(Padding(
            padding: const EdgeInsets.only(bottom: 8), child: _card(d)));
      }
    }
    final loose = _docs.where((d) => d.group.isEmpty).toList();
    if (loose.isNotEmpty || order.isEmpty) {
      out.add(_groupHeader('', loose.length));
      if (!_collapsed.contains('')) {
        for (final d in loose) {
          out.add(Padding(
              padding: const EdgeInsets.only(bottom: 8), child: _card(d)));
        }
      }
    }
    return out;
  }

  /// 组头整行 46 高 —— 手指点得中；左边的箭头才是「折叠」的暗示。
  Widget _groupHeader(String name, int n) {
    final open = !_collapsed.contains(name);
    return InkWell(
      onTap: () => setState(() {
        if (open) {
          _collapsed.add(name);
        } else {
          _collapsed.remove(name);
        }
      }),
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        height: 46,
        child: Row(
          children: [
            Icon(open ? Icons.expand_more : Icons.chevron_right,
                size: 20, color: T.textFaint),
            const SizedBox(width: 2),
            Expanded(
              child: Text(name.isEmpty ? '未分组' : name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(15,
                      color: name.isEmpty ? T.textFaint : T.textDim,
                      weight: FontWeight.w600)),
            ),
            Text('$n', style: ui(12, color: T.textFaint)),
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }

  /// 换组：底部弹一排组名。移动端不放输入框 —— 打字建组是桌面活，
  /// 手机上只需要"放进哪个已有的组"。
  Future<void> _pickGroup(KnowledgeDocInfo d) async {
    final pid = widget.state.currentProject?.id;
    if (pid == null) return;
    final pick = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: T.surfaceAlt,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Row(
                children: [
                  Expanded(child: Text('移到哪个分组', style: mSubtitle())),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.border),
            ListTile(
              leading: const Icon(Icons.folder_off_outlined, size: 20),
              title: const Text('未分组'),
              trailing: d.group.isEmpty
                  ? const Icon(Icons.check, size: 18, color: T.green)
                  : null,
              onTap: () => Navigator.pop(ctx, ''),
            ),
            for (final g in _groups)
              ListTile(
                leading: const Icon(Icons.folder_outlined, size: 20),
                title: Text(g),
                trailing: d.group == g
                    ? const Icon(Icons.check, size: 18, color: T.green)
                    : null,
                onTap: () => Navigator.pop(ctx, g),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (pick == null || !mounted) return;
    try {
      await widget.state.client.assignKnowledgeGroup(pid, [d.id], pick);
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('换组失败：$e')),
      );
    }
  }

  Widget _card(KnowledgeDocInfo d) {
    return MCard(
      onTap: () => _open(d),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(d.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(16, weight: FontWeight.w600)),
              ),
              if (d.always)
                _tag('常驻', T.accent)
              else if (d.enabled)
                _tag('启用', T.green)
              else
                _tag('停用', T.textFaint),
            ],
          ),
          const SizedBox(height: 4),
          Text('${d.kind} · ${d.chars} 字 · ${d.chunks} 块 · ${d.scopeLabel}',
              style: mCaption()),
          if (d.preview.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(d.preview.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: mBody(T.textDim, 14.5)),
          ],
        ],
      ),
    );
  }

  Widget _tag(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(text, style: ui(11.5, color: color, weight: FontWeight.w600)),
      );

  Future<void> _open(KnowledgeDocInfo d) async {
    final pid = widget.state.currentProject?.id;
    if (pid == null) return;
    Object? content;
    try {
      final data = await widget.state.client.readKnowledgeDoc(pid, d.id);
      content = data['content'] ?? data['text'] ?? '';
    } catch (e) {
      content = '读取失败：$e';
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: T.surfaceAlt,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.8,
        minChildSize: 0.45,
        maxChildSize: 1,
        expand: false,
        builder: (ctx2, scroll) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(d.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mSubtitle()),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.pop(ctx2),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: T.border),
            Expanded(
              child: ListView(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                children: [
                  Text(content.toString(), style: mBody(T.text, 15)),
                ],
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: _toggle(
                            label: d.enabled ? '停用此资料' : '启用此资料',
                            onTap: () async {
                              await widget.state.client
                                  .updateKnowledgeDoc(pid, d.id, {'enabled': !d.enabled});
                              if (ctx2.mounted) Navigator.pop(ctx2);
                              _load();
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _toggle(
                            label: d.always ? '取消常驻' : '设为常驻',
                            primary: true,
                            onTap: () async {
                              await widget.state.client
                                  .updateKnowledgeDoc(pid, d.id, {'always': !d.always});
                              if (ctx2.mounted) Navigator.pop(ctx2);
                              _load();
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 44,
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx2);
                          _pickGroup(d);
                        },
                        icon: const Icon(Icons.folder_outlined, size: 18),
                        label: Text(
                          d.group.isEmpty ? '分组：未分组' : '分组：${d.group}',
                          style: ui(14, color: T.textDim),
                        ),
                        style: OutlinedButton.styleFrom(
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10)),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _toggle(
      {required String label, required VoidCallback onTap, bool primary = false}) {
    return SizedBox(
      height: 44,
      child: primary
          ? FilledButton(
              onPressed: onTap,
              style: FilledButton.styleFrom(
                backgroundColor: T.accent,
                foregroundColor: T.onAccent,
                shape:
                    RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: Text(label,
                  style: ui(14, weight: FontWeight.w600, color: T.onAccent)),
            )
          : OutlinedButton(
              onPressed: onTap,
              style: OutlinedButton.styleFrom(
                shape:
                    RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: Text(label, style: ui(14, color: T.textDim)),
            ),
    );
  }
}
