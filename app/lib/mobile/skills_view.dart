import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import 'm_ui.dart';

/// 技能包：给 AI 的"操作手册"（怎么写对话、怎么押韵、某个题材的行规）。
///
/// 手机端能看、能开关、能改"自动加载"，导入仍然留给桌面。
class SkillsView extends StatefulWidget {
  const SkillsView({super.key, required this.state});

  final AppState state;

  @override
  State<SkillsView> createState() => _SkillsViewState();
}

class _SkillsViewState extends State<SkillsView> {
  List<SkillInfo> _skills = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant SkillsView old) {
    super.didUpdateWidget(old);
    if (old.state.currentProject?.id != widget.state.currentProject?.id) _load();
  }

  Future<void> _load() async {
    final pid = widget.state.currentProject?.id;
    if (pid == null) {
      setState(() {
        _skills = const [];
        _loading = false;
      });
      return;
    }
    setState(() => _loading = true);
    try {
      final list = await widget.state.client.skills(pid);
      if (!mounted) return;
      setState(() {
        _skills = list;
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
    final on = _skills.where((s) => s.enabled).length;
    return MPage(
      title: '技能包',
      subtitle: widget.state.currentProject == null
          ? '未打开书'
          : '${_skills.length} 个 · $on 个已启用',
      actions: [
        IconButton(
          tooltip: '刷新',
          icon: const Icon(Icons.refresh, size: 20, color: T.textDim),
          onPressed: _load,
        ),
      ],
      child: _body(),
    );
  }

  Widget _body() {
    if (widget.state.currentProject == null) {
      return const MEmpty(
        icon: Icons.extension_outlined,
        title: '还没有打开的书',
        body: '技能包跟着书走。先去「书架」挑一本。',
      );
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_error != null) {
      return MEmpty(
        icon: Icons.error_outline,
        title: '读不到技能包',
        body: _error!,
        primaryLabel: '重试',
        onPrimary: _load,
      );
    }
    if (_skills.isEmpty) {
      return const MEmpty(
        icon: Icons.extension_outlined,
        title: '还没有技能包',
        body: '',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.only(bottom: 40),
      itemCount: _skills.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) => _card(_skills[i]),
    );
  }

  Widget _card(SkillInfo s) {
    return MCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(s.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ui(16, weight: FontWeight.w600)),
                        ),
                        const SizedBox(width: 6),
                        Text('v${s.version}', style: mCaption()),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text('${s.files} 个文件 · ${s.chars} 字',
                        style: mCaption()),
                  ],
                ),
              ),
              Switch(
                value: s.enabled,
                activeThumbColor: T.accent,
                onChanged: (v) async {
                  await widget.state.client
                      .setSkillFlags(widget.state.currentProject!.id, s.slug,
                          enabled: v);
                  _load();
                },
              ),
            ],
          ),
          if (s.description.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(s.description.trim(),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: mBody(T.textDim, 14.5)),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              _auto(s),
              if (s.warnings.isNotEmpty) ...[
                const SizedBox(width: 8),
                const Icon(Icons.warning_amber_rounded, size: 14, color: T.red),
                const SizedBox(width: 4),
                Text('${s.warnings.length} 条提醒', style: mCaption(T.red)),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _auto(SkillInfo s) {
    final on = s.autoLoad;
    return InkWell(
      onTap: () async {
        await widget.state.client.setSkillFlags(
            widget.state.currentProject!.id, s.slug,
            autoLoad: !on);
        _load();
      },
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: on ? T.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: on ? T.accent : T.inkLine),
        ),
        child: Text(on ? '自动加载' : '按需加载',
            style: ui(12, color: on ? T.accent : T.textFaint)),
      ),
    );
  }
}
