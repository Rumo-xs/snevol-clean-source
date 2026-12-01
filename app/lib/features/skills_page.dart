import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/native_bridge.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';
import 'skill_detail.dart';
import '../core/ink_icons.dart';

/// 技能包：按 SKILL.md 标准协议装载的写作规范。
///
/// 列表只显示"有哪些、开没开"；规范正文在详情里看。把它做成可浏览的资产，
/// 而不是一个上传框 —— 用户需要知道模型到底被什么规矩约束着。
class SkillsPage extends StatefulWidget {
  const SkillsPage({super.key, required this.state, this.embedded = false});

  final AppState state;

  /// 嵌在弹框里时不重复画标题行。
  final bool embedded;

  @override
  State<SkillsPage> createState() => _SkillsPageState();
}

class _SkillsPageState extends State<SkillsPage> {
  List<SkillInfo> _skills = const [];
  String? _sel;
  String? _loadedFor;
  bool _loading = false;
  bool _busy = false;
  bool _importing = false;
  bool _autoLoad = false;
  String? _error;
  final _path = TextEditingController();

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    // 拖进窗口的路径由 C++ 的 WM_DROPFILES 写进这个 notifier。
    // 技能页之前没接，所以"能拖"只是句文案。
    droppedFile.addListener(_onDropped);
    _load();
  }

  @override
  void didUpdateWidget(covariant SkillsPage old) {
    super.didUpdateWidget(old);
    if (s.currentProject?.id != _loadedFor) _load();
  }

  @override
  void dispose() {
    droppedFile.removeListener(_onDropped);
    _path.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final pid = s.currentProject?.id;
    _loadedFor = pid;
    if (pid == null) {
      setState(() => _skills = const []);
      return;
    }
    setState(() => _loading = true);
    try {
      final items = await s.client.skills(pid);
      if (!mounted) return;
      setState(() {
        _skills = items;
        if (_sel != null && !items.any((k) => k.slug == _sel)) _sel = null;
        _sel ??= items.isEmpty ? null : items.first.slug;
      });
    } catch (e) {
      if (mounted) setState(() => _error = _friendly(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _friendly(Object e) {
    final s = '$e';
    if (s.contains('404')) {
      return '引擎上没有这个接口（404）。8787 端口上跑的很可能是旧引擎进程——'
          '关掉它、重新启动引擎，再打开这个窗口。';
    }
    return s;
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 3)),
    );
  }

  Future<void> _pick(String mode, String title) async {
    // 桌面端**直接弹系统对话框**。
    // 之前走引擎的 /v1/system/pick —— 引擎没有 UI，永远回 ok:false，
    // 用户点一下得到的就是一句「选择框不可用」的黑框。
    final got = mode == 'dir' ? await pickFolder() : await pickEbookFile();
    if (got == null || got.trim().isEmpty) return; // 取消：什么都不做，不弹提示
    if (!mounted) return;
    setState(() {
      _path.text = got.trim();
      _importing = true;
    });
  }

  /// 拖进窗口：C++ 那边已经接了 WM_DROPFILES，这里只要监听就行。
  void _onDropped() {
    final path = droppedFile.value;
    if (path == null || path.trim().isEmpty) return;
    droppedFile.value = null;
    if (!mounted) return;
    setState(() {
      _path.text = path.trim();
      _importing = true;
    });
  }

  Future<void> _install() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final path = _path.text.trim();
    if (path.isEmpty) {
      _toast('先给一个目录或 zip 路径');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final meta = await s.client.installSkill(pid, path: path, autoLoad: _autoLoad);
      if (!mounted) return;
      await _load();
      if (!mounted) return;
      setState(() {
        _importing = false;
        _path.clear();
        _autoLoad = false;
        _sel = meta.slug;
      });
      _toast('已安装《${meta.name}》');
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pasteNew() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('粘贴 SKILL.md', style: ui(14, weight: FontWeight.w600)),
        content: SizedBox(
          width: 640,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                maxLines: 14,
                style: ui(11.5, height: 1.7),
                decoration: const InputDecoration(
                  hintText: '---\nname: my-style\ndescription: 一句话说明何时该用\n---\n\n# 规范正文…',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('安装'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (text == null || text.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final meta = await s.client.installSkill(pid, content: text, autoLoad: _autoLoad);
      if (!mounted) return;
      await _load();
      if (!mounted) return;
      setState(() {
        _importing = false;
        _sel = meta.slug;
      });
      _toast('已安装《${meta.name}》');
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (s.currentProject == null) {
      return const EmptyHint(
        icon: Icons.extension_outlined,
        title: '先在书库里打开一本书',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(),
        const Divider(height: 1, color: T.border),
        if (_error != null) _errorBar(),
        Expanded(
          child: Row(
            children: [
              SizedBox(width: 300, child: _list()),
              const VerticalDivider(width: 1, color: T.border),
              Expanded(child: _right()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _header() {
    final auto = _skills.where((k) => k.autoLoad).length;
    final chars = _skills.where((k) => k.autoLoad).fold<int>(0, (a, k) => a + k.chars);
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      color: T.surface,
      child: Row(
        children: [
          if (!widget.embedded) ...[
            Text('技能包', style: ui(14, weight: FontWeight.w600)),
            const SizedBox(width: 10),
            Text('SKILL.md 标准协议 · 渐进披露', style: ui(10.5, color: T.textFaint)),
            const SizedBox(width: 14),
          ],
          MetaChip('${_skills.length} 个', color: T.textFaint),
          const SizedBox(width: 6),
          MetaChip('自动加载 $auto 个 / $chars 字', color: auto > 0 ? T.accent : T.textFaint),
          const Spacer(),
          PanelButton(
            label: '导入技能包',
            icon: Icons.unarchive_outlined,
            primary: true,
            onTap: () => setState(() {
              _importing = true;
              _sel = null;
            }),
          ),
          const SizedBox(width: 6),
          PanelButton(label: '粘贴新建', icon: Icons.content_paste, onTap: _pasteNew),
        ],
      ),
    );
  }

  Widget _errorBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      color: T.red.withValues(alpha: 0.1),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: Text(_error!, style: ui(10.5, color: T.red, height: 1.6))),
          const SizedBox(width: 8),
          PanelButton(label: '重试', icon: Icons.refresh, onTap: _load),
          const SizedBox(width: 4),
          InkWell(
            onTap: () => setState(() => _error = null),
            child: const Padding(
              padding: EdgeInsets.all(2),
              child: BrushIcon(Icons.close, size: 14, color: T.red),
            ),
          ),
        ],
      ),
    );
  }

  Widget _list() {
    return Column(
      children: [
        Expanded(
          child: _skills.isEmpty
              ? EmptyHint(
                  icon: Icons.extension_outlined,
                  title: _loading ? '读取中…' : '还没有技能包',
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 10, 8, 14),
                  itemCount: _skills.length,
                  itemBuilder: (_, i) => _tile(_skills[i]),
                ),
        ),
      ],
    );
  }

  Widget _tile(SkillInfo k) {
    final sel = k.slug == _sel && !_importing;
    return InkWell(
      onTap: () => setState(() {
        _sel = k.slug;
        _importing = false;
      }),
      child: Container(
        padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
        margin: const EdgeInsets.only(bottom: 2),
        decoration: BoxDecoration(
          color: sel ? T.inkSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(T.radiusSm),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 5,
                  height: 5,
                  margin: const EdgeInsets.only(right: 7),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: k.enabled ? T.green : T.textFaint,
                  ),
                ),
                Expanded(
                  child: Text(k.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(12.5,
                          color: k.enabled ? T.text : T.textFaint,
                          weight: sel ? FontWeight.w600 : FontWeight.w400)),
                ),
                if (k.autoLoad) const MetaChip('自动', color: T.accent),
              ],
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Text(
                k.description.isEmpty ? k.slug : k.description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ui(9.5, color: T.textFaint, height: 1.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _right() {
    if (_importing) return _importPanel();
    if (_sel == null) {
      return const EmptyHint(
        icon: Icons.touch_app_outlined,
        title: '选一个技能包',
      );
    }
    final skill = _skills.firstWhere((k) => k.slug == _sel);
    return SkillDetail(
      key: ValueKey(_sel),
      state: s,
      skill: skill,
      onChanged: _load,
      onDeleted: () {
        setState(() => _sel = null);
        _load();
      },
    );
  }

  Widget _importPanel() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 24),
      children: [
        Row(
          children: [
            Text('导入技能包', style: ui(15, weight: FontWeight.w600)),
            const Spacer(),
            PanelButton(label: '取消', onTap: () => setState(() => _importing = false)),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '目录 / .zip / SKILL.md',
          style: ui(10.5, color: T.textFaint, height: 1.8),
        ),
        const SizedBox(height: 16),
        const FieldLabel('路径', hint: '目录或 zip 的绝对路径'),
        TextField(
          controller: _path,
          style: ui(12),
          decoration: const InputDecoration(
            hintText: '绝对路径：.zip 文件，或已解压的技能文件夹',
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            PanelButton(
              label: '选目录',
              icon: Icons.folder_open_outlined,
              onTap: () => _pick('dir', '选择技能包目录'),
            ),
            const SizedBox(width: 8),
            PanelButton(
              label: '选 zip',
              icon: Icons.archive_outlined,
              onTap: () => _pick('files', '选择技能包 zip'),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            Switch(
              value: _autoLoad,
              onChanged: (v) => setState(() => _autoLoad = v),
              activeThumbColor: T.accent,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('安装后自动加载正文', style: ui(11.5)),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            PanelButton(
              label: '安装',
              icon: Icons.download_done,
              primary: true,
              busy: _busy,
              onTap: _busy ? null : _install,
            ),
            const SizedBox(width: 10),
            const Spacer(),
          ],
        ),
      ],
    );
  }
}
