import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import 'blueprint_tabs.dart';
import '../core/ink_icons.dart';
import '../core/ink_tabs.dart';
import '../widgets/page_header.dart';

/// 蓝图：全书设定、角色卡、卷、伏笔。
/// 这些不填，上下文分层就只能按"全部角色 + 最近章节"猜，长篇必漂。
class BlueprintPage extends StatefulWidget {
  const BlueprintPage({super.key, required this.state});

  final AppState state;

  @override
  State<BlueprintPage> createState() => _BlueprintPageState();
}

class _BlueprintPageState extends State<BlueprintPage> {
  int _tab = 0;
  String? _loadedFor;
  bool _saving = false;
  String? _msg;

  late TextEditingController _title = TextEditingController();
  late TextEditingController _premise = TextEditingController();
  late TextEditingController _logline = TextEditingController();
  List<CharDraft> _chars = [];
  List<VolumeDraft> _vols = [];
  List<DebtDraft> _debts = [];

  AppState get s => widget.state;

  @override
  void dispose() {
    _disposeAll();
    super.dispose();
  }

  void _disposeAll() {
    _title.dispose();
    _premise.dispose();
    _logline.dispose();
    for (final c in _chars) {
      c.dispose();
    }
    for (final v in _vols) {
      v.dispose();
    }
    for (final d in _debts) {
      d.dispose();
    }
    _chars = [];
    _vols = [];
    _debts = [];
  }

  void _load() {
    final p = s.currentProject;
    _disposeAll();
    _title = TextEditingController(text: p?.title ?? '');
    _premise = TextEditingController(text: p?.premise ?? '');
    _logline = TextEditingController(text: p?.logline ?? '');
    _chars = [
      for (final c in p?.characters ?? [])
        CharDraft(
          id: c.id,
          name: c.name,
          role: c.role.isEmpty ? '配角' : c.role,
          desc: c.desc,
          aliases: c.aliases.join('，'),
          gender: c.gender,
          age: c.age,
          identity: c.identity,
          personality: c.personality,
          appearance: c.appearance,
          skills: c.skills,
          speech: c.speech,
          background: c.background,
          status: c.status,
          firstChapter: c.firstChapter,
        ),
    ];
    _vols = [
      for (final v in p?.volumes ?? const <VolumeInfo>[])
        VolumeDraft(index: v.index, title: v.title, summary: v.summary),
    ];
    if (_vols.isEmpty) _vols = [VolumeDraft(index: 1, title: '第一卷')];
    _debts = [
      for (final d in p?.debts ?? [])
        DebtDraft(id: d.id, name: d.name, planted: d.planted, due: d.due, resolved: d.resolved),
    ];
    _loadedFor = p?.id;
    _msg = null;
  }

  Future<void> _save() async {
    final p = s.currentProject;
    if (p == null) return;
    setState(() {
      _saving = true;
      _msg = null;
    });
    try {
      await s.client.updateProject(p.id, {
        'title': _title.text.trim(),
        'premise': _premise.text,
        'logline': _logline.text,
        'characters': [
          for (var i = 0; i < _chars.length; i++) _chars[i].toJson(i),
        ],
        'volumes': [for (final v in _vols) v.toJson()],
        'debts': [
          for (var i = 0; i < _debts.length; i++) _debts[i].toJson(i),
        ],
      });
      await s.reloadCurrentProject();
      if (mounted) setState(() => _msg = '已保存');
    } catch (e) {
      if (mounted) setState(() => _msg = '保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = s.currentProject;
    if (p == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const BrushIcon(Icons.menu_book_outlined, size: 34, color: T.textFaint),
            const SizedBox(height: 14),
            Text('先在「书库」打开一本长篇', style: ui(13, color: T.textDim)),
          ],
        ),
      );
    }
    if (_loadedFor != p.id) _load();

    return Column(
      children: [
        _header(p.title),
        _tabBar(),
        Expanded(child: _body(p)),
      ],
    );
  }

  Widget _header(String name) {
    return PageHeader(
      title: '蓝图',
      meta: name,
      trailing: [
        if (_msg != null)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Text(_msg!,
                style: ui(11, color: _msg!.startsWith('已') ? T.green : T.red)),
          ),
        HeaderAction(
          label: _saving ? '保存中…' : '保存',
          icon: Icons.save_outlined,
          primary: true,
          onTap: _saving ? null : _save,
        ),
      ],
    );
  }

  Widget _tabBar() {
    const labels = ['全书', '角色', '卷', '伏笔'];
    const tabW = 84.0;
    // 和左侧导航同一套：**一个**版框 + 界行分栏，不是一个标签一个框。
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: ClassicGroup(
          count: labels.length,
          itemExtent: tabW,
          axis: Axis.horizontal,
          seed: 23,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < labels.length; i++)
                GestureDetector(
                  onTap: () => setState(() => _tab = i),
                  behavior: HitTestBehavior.opaque,
                  child: SizedBox(
                    width: tabW,
                    height: 46,
                    child: Stack(
                      children: [
                        if (_tab == i)
                          const Positioned.fill(
                            child: ColoredBox(color: Color(0x122A2723)),
                          ),
                        Center(
                          child: Text(
                            labels[i],
                            style: TextStyle(
                              fontFamily: 'MaShanZheng',
                              fontFamilyFallback: const ['KaiTi', '楷体', 'SimSun'],
                              fontSize: 17,
                              height: 1.1,
                              color: _tab == i ? T.text : T.textFaint,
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
      ),
    );
  }

  Widget _body(dynamic p) {
    switch (_tab) {
      case 0:
        return _globalTab();
      case 1:
        return CharacterTab(
          items: _chars,
          onAdd: () => setState(() => _chars.add(CharDraft())),
          onRemove: (i) => setState(() => _chars.removeAt(i).dispose()),
        );
      case 2:
        return VolumeTab(
          items: _vols,
          onAdd: () => setState(() {
            _vols.add(VolumeDraft(index: _vols.length + 1));
          }),
        );
      default:
        return DebtTab(
          items: _debts,
          chapterIds: [for (final c in p.chapters) c.id],
          onAdd: () => setState(() => _debts.add(DebtDraft())),
          onRemove: (i) => setState(() => _debts.removeAt(i).dispose()),
          onChanged: () => setState(() {}),
        );
    }
  }

  Widget _globalTab() {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 40),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _label('书名'),
            _field(_title, '一句话说完这本书讲什么'),
            const SizedBox(height: 16),
            _label('一句话故事前提'),
            _field(_premise, '民国小镇，沈砚与一个不肯露面的东西共处一室……', lines: 3),
            const SizedBox(height: 16),
            _label('全书进展'),
            _field(_logline, '沈砚查清灯灭的真相，发现与三十年前的旧案有关……', lines: 5),
          ],
        ),
      ),
    );
  }

  Widget _label(String text, [String? hint]) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          children: [
            Text(text, style: ui(11.5, color: T.textDim)),
            if (hint != null) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(hint,
                    style: ui(10.5, color: T.textFaint),
                    overflow: TextOverflow.ellipsis),
              ),
            ],
          ],
        ),
      );

  Widget _field(TextEditingController c, String hint, {int lines = 1}) => TextField(
        controller: c,
        maxLines: lines,
        style: ui(13, height: 1.7),
        decoration: InputDecoration(
          hintText: hint,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
        ),
      );
}
