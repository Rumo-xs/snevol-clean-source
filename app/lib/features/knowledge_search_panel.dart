import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import '../widgets/md_text.dart';
import '../widgets/panel_widgets.dart';
import '../core/ink_icons.dart';

/// 检索测试台。
///
/// 存在的理由：知识库最大的疑问不是「存进去了吗」，而是「写这一章时它到底有没有被
/// 用上」。这里用与生成时**同一个检索器、同一个装配器**，看到什么，模型就看到什么。
class KnowledgeSearchPanel extends StatefulWidget {
  const KnowledgeSearchPanel({super.key, required this.state, this.chapterId = ''});

  final AppState state;
  final String chapterId;

  @override
  State<KnowledgeSearchPanel> createState() => _KnowledgeSearchPanelState();
}

class _KnowledgeSearchPanelState extends State<KnowledgeSearchPanel> {
  final _query = TextEditingController();
  List<KnowledgeHit> _hits = const [];
  bool _loading = false;
  bool _scopeToChapter = false;
  Map<String, dynamic>? _block;
  String? _error;

  AppState get s => widget.state;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final pid = s.currentProject?.id;
    final q = _query.text.trim();
    if (pid == null || q.isEmpty) return;
    setState(() {
      _loading = true;
      _error = null;
      _block = null;
    });
    try {
      final data = await s.client.searchKnowledge(
        pid,
        q,
        chapterId: _scopeToChapter ? widget.chapterId : '',
        topK: 12,
      );
      if (!mounted) return;
      setState(() {
        _hits = ((data['hits'] as List?) ?? [])
            .map((e) => KnowledgeHit.fromJson((e as Map).cast<String, dynamic>()))
            .toList();
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _previewBlock() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await s.client.knowledgeBlock(
        pid,
        instruction: _query.text.trim(),
        chapterId: _scopeToChapter ? widget.chapterId : '',
      );
      if (mounted) setState(() => _block = data);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          color: T.surface,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _query,
                      style: ui(12.5),
                      onSubmitted: (_) => _search(),
                      decoration: const InputDecoration(
                        hintText: '输入专名或事件，如：玄天宗 掌门 石阶',
                        prefixIcon: BrushIcon(Icons.search, size: 16, color: T.textFaint),
                        prefixIconConstraints: BoxConstraints(minWidth: 36),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  PanelButton(
                    label: '检索',
                    icon: Icons.manage_search,
                    primary: true,
                    busy: _loading,
                    onTap: _search,
                  ),
                  const SizedBox(width: 6),
                  PanelButton(
                    label: '看装配效果',
                    icon: Icons.view_agenda_outlined,
                    onTap: _previewBlock,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  _checkbox(
                    '只用当前章可见的资料',
                    _scopeToChapter,
                    (v) => setState(() => _scopeToChapter = v),
                  ),
                  const SizedBox(width: 14),
                  Text(
                    widget.chapterId.isEmpty
                        ? '没有打开章节，作用域过滤不可用'
                        : (_scopeToChapter ? '作用域：${widget.chapterId}' : '作用域：全部启用资料'),
                    style: ui(10, color: T.textFaint),
                  ),
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 1, color: T.border),
        Expanded(child: _resultArea()),
      ],
    );
  }

  Widget _checkbox(String label, bool value, ValueChanged<bool> onChanged) {
    return InkWell(
      onTap: () => onChanged(!value),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: Checkbox(
              value: value,
              onChanged: (v) => onChanged(v ?? false),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              side: const BorderSide(color: T.borderStrong),
              activeColor: T.accent,
            ),
          ),
          const SizedBox(width: 6),
          Text(label, style: ui(10.5, color: T.textDim)),
        ],
      ),
    );
  }

  Widget _resultArea() {
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(_error!, style: ui(11, color: T.red)),
      );
    }
    if (_block != null) return _blockView(_block!);
    if (_hits.isEmpty) {
      return EmptyHint(
        icon: Icons.travel_explore,
        title: _loading ? '检索中…' : '还没有检索结果',
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      itemCount: _hits.length,
      itemBuilder: (_, i) {
        final h = _hits[i];
        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: T.surface,
            borderRadius: BorderRadius.circular(T.radiusSm),
            border: Border.all(color: T.inkLine),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(h.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(12, weight: FontWeight.w600, color: T.text)),
                  ),
                  MetaChip('相关度 ${h.score.toStringAsFixed(2)}', color: T.accent),
                  const SizedBox(width: 6),
                  MetaChip('${h.chars} 字', color: T.textFaint),
                  if (h.always) ...[
                    const SizedBox(width: 6),
                    const MetaChip('常驻', color: T.green),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Text(h.snippet, style: serif(12, color: T.textDim, height: 1.75)),
            ],
          ),
        );
      },
    );
  }

  Widget _blockView(Map<String, dynamic> data) {
    final text = data['text'] as String? ?? '';
    final tokens = (data['tokens'] as num?)?.toInt() ?? 0;
    final hits = (data['hits'] as List?) ?? const [];
    if (text.isEmpty) {
      return EmptyHint(
        icon: Icons.inbox_outlined,
        title: '这一章不会注入任何资料',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          color: T.surfaceAlt,
          child: Row(
            children: [
              Text('装配结果', style: ui(11.5, weight: FontWeight.w600)),
              const SizedBox(width: 10),
              MetaChip('≈$tokens token', color: T.blue),
              const SizedBox(width: 6),
              MetaChip('${hits.length} 段', color: T.textFaint),
              const Spacer(),
              PanelButton(
                label: '关闭',
                icon: Icons.close,
                onTap: () => setState(() => _block = null),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            // 片段是从资料里切出来的原文，含 markdown 记号 —— 按 md 渲染
            child: MdText(text, style: serif(12.5, height: 1.85)),
          ),
        ),
      ],
    );
  }
}
