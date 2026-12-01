import '../core/agent_debug.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:snevol_engine/snevol_engine.dart' show Paths, joinPath;

import '../core/app_state.dart';
import '../core/group_palette.dart';
import '../core/native_bridge.dart';
import '../core/paged_edit.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';
import 'knowledge_detail.dart';
import 'knowledge_images.dart';
import 'knowledge_global.dart';
import 'knowledge_search_panel.dart';
import '../core/ink_icons.dart';

/// 知识库：用户自己放进去的设定资料。
///
/// 与「已确立事实」不是一回事：事实是引擎从正文里抽的，回答"已经写了什么"；
/// 这里是作者给的依据，回答"这本书依据什么写"。两者混用，模型就会把设定当回忆。
class KnowledgePage extends StatefulWidget {
  const KnowledgePage({
    super.key,
    required this.state,
    this.embedded = false,
    this.initialDocId,
  });

  final AppState state;

  /// 从软链接 `[[k004]]` 跳过来时，直接选中这一篇
  final String? initialDocId;

  /// 嵌在弹框里时不画标题行 —— 弹框自己有一条标题，重复两遍很挤。
  final bool embedded;

  @override
  State<KnowledgePage> createState() => _KnowledgePageState();
}

class _KnowledgePageState extends State<KnowledgePage> {
  List<KnowledgeDocInfo> _docs = const [];

  /// 分组名单（含空组）。文档里出现但名单没有的组会在渲染时补进去。
  List<String> _groups = const [];

  /// 收起来的分组。
  ///
  /// **默认全折叠**：组一多，一屏全是条目反而找不到组。
  /// 具体折了哪些按项目持久化，下次打开与上次一致（见 `_readFolds`）。
  final Set<String> _collapsed = {};

  /// 反链：docId → 正文里引用了它的那些文档。由 `_computeBacklinks` 扫出来。
  Map<String, Set<String>> _backlinks = const {};
  String? _sel;
  String? _loadedFor;
  String _filter = '';
  bool _loading = false;
  bool _busy = false;
  bool _creating = false;
  int _tab = 0;
  String? _error;
  final _newTitle = TextEditingController();
  final _newBody = TextEditingController();
  bool _newAlways = false;

  /// 新建时正文也按段：粘一篇 600KB 的资料进来，编辑器只接第一段。
  /// `_newPages.join()` 才是真正的全文（保存时用它，不用 `_newBody.text`）。
  List<String> _newPages = const [''];
  int _newPage = 0;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant KnowledgePage old) {
    super.didUpdateWidget(old);
    if (s.currentProject?.id != _loadedFor) _load();
  }

  @override
  void dispose() {
    _newTitle.dispose();
    _newBody.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final pid = s.currentProject?.id;
    _loadedFor = pid;
    if (pid == null) {
      setState(() => _docs = const []);
      return;
    }
    setState(() => _loading = true);
    try {
      final docs = await s.client.knowledgeDocs(pid);
      // 分组单列一个请求。它挂了不该让整页打不开 —— 退化成"全部未分组"
      // 也还能正常读写资料，而分组只是归类。
      var groups = <String>[];
      try {
        final g = await s.client.knowledgeGroups(pid);
        groups = [for (final n in (g['groups'] as List?) ?? const []) '$n'];
      } catch (e) {
        agentTrace('warn', '_load 失败：$e');
        groups = const [];
      }
      if (!mounted) return;
      // 折叠状态按项目存。没有记录时把当前所有组都折起来（需求：默认折叠）。
      final saved = (await _readFolds())[pid];
      if (!mounted) return;
      setState(() {
        _docs = docs;
        _groups = groups;
        _collapsed
          ..clear()
          ..addAll(saved ?? groups);
        // 图片库不是一篇资料，不该被"文档列表里没有就清空"这条规则误伤
        if (_sel != null && _sel != '__images__' && !docs.any((d) => d.id == _sel)) {
          _sel = null;
        }
        final want = widget.initialDocId;
        if (want != null && docs.any((d) => d.id == want)) {
          _sel = want;
        }
        // 停在图片库时不要自动跳回第一篇资料
        if (_sel != '__images__') _sel ??= docs.isEmpty ? null : docs.first.id;
      });
      // 反向链接在后台算，不挡列表出现
      _computeBacklinks();
    } catch (e) {
      if (mounted) setState(() => _error = _friendly(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 404 基本只有一个原因：8787 上还是旧引擎进程。直接把话说明白，别只甩一串英文。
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

  Future<void> _pickAndImport() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() => _busy = true);
    try {
      // 手机 / 平板：引擎不弹系统对话框，直接走原生 SAF。选完原生已经把
      // content:// 复制成真实路径，引擎照常按路径读。
      if (Platform.isAndroid || Platform.isIOS) {
        final paths = await pickFiles();
        if (!mounted) return;
        setState(() => _busy = false);
        if (paths.isEmpty) return;          // 用户取消
        await _doImport(paths);
        return;
      }
      final picked = await s.client.pickPaths(
        mode: 'files',
        title: '选择要加入知识库的文档（txt / md / docx / epub / html）',
      );
      // 选文件期间用户可能已经切走：此时 setState 会打到一个已销毁的 State
      if (!mounted) return;
      if (picked['ok'] != true) {
        // 选择框不可用或报错：退化成手填路径，不能把整条链路卡死
        setState(() => _busy = false);
        await _importByPath(picked['error']?.toString() ?? '');
        return;
      }
      final paths = ((picked['paths'] as List?) ?? []).map((e) => '$e').toList();
      if (paths.isEmpty) return;
      await _doImport(paths);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importByPath(String reason) async {
    final ctrl = TextEditingController();
    final paths = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('从路径导入', style: ui(14, weight: FontWeight.w600)),
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (reason.isNotEmpty) ...[
                Text(reason, style: ui(10.5, color: T.red, height: 1.6)),
                const SizedBox(height: 8),
              ],
              Text('每行一个路径',
                  style: ui(10.5, color: T.textFaint, height: 1.6)),
              const SizedBox(height: 8),
              TextField(
                controller: ctrl,
                maxLines: 5,
                style: ui(12),
                decoration: const InputDecoration(
                  hintText: r'E:\资料\世界观.docx',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(
              ctx,
              ctrl.text.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList(),
            ),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (paths == null || paths.isEmpty) return;
    await _doImport(paths);
  }

  Future<void> _doImport(List<String> paths) async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final data = await s.client.importKnowledgeFiles(pid, paths);
      if (!mounted) return;
      final results = (data['results'] as List?) ?? const [];
      final ok = results.where((r) => (r as Map)['ok'] == true).length;
      final fails = results
          .where((r) => (r as Map)['ok'] != true)
          .map((r) => '${(r as Map)['path']}：${r['error']}')
          .toList();
      if (fails.isNotEmpty) setState(() => _error = fails.join('\n'));
      await _load();
      _toast('导入 $ok / ${results.length} 个文件');
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _create() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    // 当前段的最新内容先写回，再拼全文 —— 直接取 `_newBody.text` 只会存下第一段。
    if (_newPage >= 0 && _newPage < _newPages.length) {
      _newPages[_newPage] = _newBody.text;
    }
    final fullText = _newPages.join();
    // **只填标题也要能建**。「先建个空本子，再进去慢慢写」是最常见的用法，
    // 以前这里只要正文空就拦下并提示「正文是空的」，看起来就是新建保存不了。
    // 现在只在标题和正文**都**空时才拦 —— 那种情况确实没什么可存的。
    if (fullText.trim().isEmpty && _newTitle.text.trim().isEmpty) {
      _toast('标题和正文至少填一个');
      return;
    }
    setState(() => _busy = true);
    try {
      final data = await s.client.createKnowledgeDoc(
        pid,
        title: _newTitle.text.trim(),
        content: fullText,
        always: _newAlways,
      );
      // 引擎早期只回 {ok, id, docs}，没有 doc —— 硬转 Map 会抛
      // 「Null is not a subtype of Map」。两种形状都认。
      final doc = (data['doc'] as Map?)?.cast<String, dynamic>();
      final newId = (doc?['id'] ?? data['id']) as String?;
      _newTitle.clear();
      _newBody.clear();
      _newPages = const [''];
      _newPage = 0;
      _newAlways = false;
      await _load();
      if (!mounted) return;
      setState(() {
        _creating = false;
        _tab = 0;
        _sel = newId;
      });
    } catch (e) {
      _toast('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 新建面板的段切换。和详情页同一套语义：先写回当前段，再换。
  void _newGoPage(int i) {
    if (_newPages.isEmpty) return;
    _newPages[_newPage] = _newBody.text;
    final next = i.clamp(0, _newPages.length - 1);
    if (next == _newPage) return;
    setState(() {
      _newPage = next;
      _newBody.text = _newPages[next];
      _newBody.selection = const TextSelection.collapsed(offset: 0);
    });
  }

  /// 超长粘贴：拆段并入 `_newPages`，编辑器只留一段。
  ///
  /// 走 `TextInputFormatter` 在文本进编辑器**之前**拦 —— 22 万字进了
  /// `TextField` 再想办法，卡顿已经发生了。语义见 `core/paged_edit.dart`。
  String _absorbNewPaste(String incoming) {
    final parts = splitPages(incoming);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
    final empty = _newBody.text.trim().isEmpty;
    if (empty) {
      _newPages = [
        for (var i = 0; i < _newPages.length; i++)
          i == _newPage ? parts.first : _newPages[i],
        ...parts.skip(1),
      ];
      return parts.first;
    }
    _newPages = [..._newPages]..insertAll(_newPage + 1, parts);
    return _newBody.text;
  }

  /// 新建正文的实时总字数（当前段以编辑器为准）。
  int get _newTotalChars {
    var n = 0;
    for (var i = 0; i < _newPages.length; i++) {
      n += i == _newPage ? _newBody.text.length : _newPages[i].length;
    }
    return n;
  }

  Widget _newPagerBtn(IconData icon, VoidCallback? onTap) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(T.radiusSm),
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Icon(icon,
              size: 14,
              color: onTap == null
                  ? T.textFaint.withValues(alpha: 0.35)
                  : T.accent),
        ),
      );

  Future<void> _rebuild() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() => _busy = true);
    try {
      final data = await s.client.rebuildKnowledge(pid);
      final st = (data['stats'] as Map?)?.cast<String, dynamic>() ?? {};
      await _load();
      _toast('已重建索引：${st['docs'] ?? 0} 篇 / ${st['chunks'] ?? 0} 块');
    } catch (e) {
      _toast('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = s.currentProject;
    if (p == null) {
      return const EmptyHint(
        icon: Icons.library_books_outlined,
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
              SizedBox(width: 318, child: _list()),
              const VerticalDivider(width: 1, color: T.border),
              Expanded(child: _right()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _header() {
    final chars = _docs.fold<int>(0, (a, d) => a + d.chars);
    final chunks = _docs.fold<int>(0, (a, d) => a + d.chunks);
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      color: T.surface,
      child: Row(
        children: [
          if (!widget.embedded) ...[
            Text('知识库', style: ui(14.5, weight: FontWeight.w600)),
            const SizedBox(width: 9),
            Text('资料是依据，不是剧情', style: ui(10, color: T.textFaint)),
            const SizedBox(width: 16),
          ],
          MetaChip('${_docs.length} 篇', color: T.textDim),
          const SizedBox(width: 5),
          MetaChip('$chars 字 / $chunks 块', color: T.blue),
          const Spacer(),
          PanelButton(
            label: '新建资料',
            icon: Icons.add,
            primary: true,
            onTap: () => setState(() {
              _creating = true;
              _tab = 0;
              _sel = null;
            }),
          ),
          const SizedBox(width: 8),
          PanelButton(
            label: '导入文档',
            icon: Icons.file_open_outlined,
            busy: _busy,
            onTap: _busy ? null : _pickAndImport,
          ),
          const SizedBox(width: 4),
          PanelButton(
            label: '重建索引',
            icon: Icons.refresh,
            emphasis: PanelEmphasis.ghost,
            onTap: _busy ? null : _rebuild,
          ),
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
          Expanded(
            child: Text(_error!, style: ui(10.5, color: T.red, height: 1.6)),
          ),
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
    final filtered = _docs.where((d) {
      if (_filter.isEmpty) return true;
      final q = _filter.toLowerCase();
      return d.title.toLowerCase().contains(q) ||
          d.preview.toLowerCase().contains(q) ||
          d.tags.any((t) => t.toLowerCase().contains(q));
    }).toList();

    // **两层**：先分「私有 / 共享」，各自再按组。
    //
    // 以前只有组这一层，共享来的条目混在里面，看不出哪些是自己这本书的、
    // 哪些是别的项目共享过来的；两个大类分开之后，组名撞车也不会串。
    final filtering = _filter.isNotEmpty;
    final rows = <Widget>[];

    for (final section in const [
      (label: '私有', shared: false),
      (label: '共享', shared: true),
    ]) {
      final part = [
        for (final d in filtered)
          if ((d.origin == 'ref') == section.shared) d
      ];
      if (part.isEmpty) {
        // 筛选时空段整段不画；不筛选时私有段永远画（哪怕是 0 篇，
        // 让用户知道这一层存在），共享段没内容就不占地方。
        if (!filtering && !section.shared) {
          rows.add(_sectionHeader(section.label, 0, section.shared));
        }
        continue;
      }
      rows.add(_sectionHeader(section.label, part.length, section.shared));

      final order = <String>[];
      for (final g in _groups) {
        if (!order.contains(g)) order.add(g);
      }
      for (final d in part) {
        if (d.group.isNotEmpty && !order.contains(d.group)) order.add(d.group);
      }
      for (final g in order) {
        final items = part.where((d) => d.group == g).toList();
        // 筛选时不留空组：屏幕上会挂一堆「0」的组头，看着像出错。
        // 共享段本来就没几个组，空组更没必要占位。
        if (items.isEmpty && (filtering || section.shared)) continue;
        rows.add(_groupHeader(g, items.length, section.shared));
        final key = _foldKey(g, section.shared);
        if (!_collapsed.contains(key)) {
          for (final d in items) {
            rows.add(_tile(d));
          }
        }
      }
      final loose = part.where((d) => d.group.isEmpty).toList();
      if (loose.isNotEmpty || (order.isEmpty && !section.shared)) {
        rows.add(_groupHeader('', loose.length, section.shared));
        if (!_collapsed.contains(_foldKey('', section.shared))) {
          for (final d in loose) {
            rows.add(_tile(d));
          }
        }
      }
    }

    return Column(
      children: [
        // 图片库：不放进分组列表 —— 它不是"资料"，是另一类资源。
        // 做成一张卡片而不是普通条目，是为了让人一眼分出"这里放的是图"。
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
          child: PanelEntry(
            icon: Icons.photo_library_outlined,
            title: '图片库',
            subtitle: '插图与封面',
            selected: _sel == '__images__',
            onTap: () => setState(() {
              _sel = '__images__';
              _tab = 0;
              _creating = false;
            }),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 6),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  onChanged: (v) => setState(() => _filter = v),
                  style: ui(12),
                  decoration: const InputDecoration(
                    hintText: '筛选资料',
                    prefixIcon: BrushIcon(Icons.search, size: 15, color: T.textFaint),
                    prefixIconConstraints: BoxConstraints(minWidth: 34),
                    contentPadding: EdgeInsets.symmetric(vertical: 7),
                  ),
                ),
              ),
              PanelIconButton(
                icon: Icons.create_new_folder_outlined,
                tip: '新建分组',
                onTap: _newGroup,
              ),
              PanelIconButton(
                icon: Icons.public,
                tip: '全局知识库（所有项目共享）',
                onTap: _openGlobal,
                color: T.accent,
              ),
            ],
          ),
        ),
        Expanded(
          child: _docs.isEmpty
              ? EmptyHint(
                  icon: Icons.auto_stories_outlined,
                  title: _loading ? '读取中…' : '知识库还是空的',
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 14),
                  children: rows,
                ),
        ),
      ],
    );
  }

  /// 一个可折叠的组头。空组也要显示 —— 否则「刚建的组去哪了」。
  ///
  /// 颜色是这组的身份：左边一条色带 + 组名同色，右栏顶部用同一色，
  /// 靠余光就能对上"这条资料属于哪个组"。
  /// 折叠键带大类前缀：私有和共享都可能有「角色卡」这个组，
  /// 只用组名当键会让折叠一个、另一个跟着收起来。
  String _foldKey(String group, bool shared) => '${shared ? 's' : 'o'}/$group';

  /// 一级分类头：私有 / 共享。
  ///
  /// 比组头大一档、不带底色色带 —— 两级要能一眼分出层次，
  /// 否则「私有」看起来只是又一个组名。
  Widget _sectionHeader(String label, int count, bool shared) {
    final c = shared ? T.accent : T.textDim;
    return Padding(
      padding: EdgeInsets.only(top: shared ? 14 : 4, bottom: 3, left: 2),
      child: Row(
        children: [
          BrushIcon(shared ? Icons.people_outline : Icons.person_outline,
              size: 13, color: c),
          const SizedBox(width: 5),
          Text(label, style: ui(12.5, weight: FontWeight.w700, color: c)),
          const SizedBox(width: 6),
          Text('$count', style: ui(10, color: T.textFaint)),
          const SizedBox(width: 8),
          Container(width: 20, height: 1, color: T.inkLine),
        ],
      ),
    );
  }

  Widget _groupHeader(String name, int count, bool shared) {
    final key = _foldKey(name, shared);
    final open = !_collapsed.contains(key);
    final label = name.isEmpty ? '未分组' : name;
    final c = groupColor(name, _groups);
    return InkWell(
      onTap: () {
        setState(() {
          if (open) {
            _collapsed.add(key);
          } else {
            _collapsed.remove(key);
          }
        });
        // 折叠是用户的显式选择，立刻落盘，别等下次加载才写
        _saveFolds();
      },
      borderRadius: BorderRadius.circular(T.radiusSm),
      child: Container(
        margin: const EdgeInsets.only(top: 5),
        padding: const EdgeInsets.fromLTRB(5, 8, 8, 7),
        decoration: BoxDecoration(
          color: groupTint(c),
          borderRadius: BorderRadius.circular(T.radiusSm),
          border: Border(left: BorderSide(color: c, width: 3)),
        ),
        child: Row(
          children: [
            BrushIcon(open ? Icons.expand_more : Icons.chevron_right,
                size: 14, color: c),
            const SizedBox(width: 3),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(11, color: c, weight: FontWeight.w600)),
            ),
            Text('$count', style: ui(9.5, color: T.textFaint)),
          ],
        ),
      ),
    );
  }

  // ---- 折叠状态的持久化 ----
  //
  // 存 app 自己的 ui 目录，不占引擎接口：这是纯界面偏好，
  // 跟项目走（每本书的组不同），换设备不需要同步。
  File get _foldFile => File(joinPath([Paths.home, 'ui', 'kb-groups.json']));

  Future<Map<String, List<String>>> _readFolds() async {
    try {
      final f = _foldFile;
      if (!f.existsSync()) return {};
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return {};
      return {
        for (final e in j.entries)
          if (e.value is List)
            '${e.key}': [for (final v in e.value as List) '$v']
      };
    } catch (e) {
      agentTrace('warn', 'knowledge_page 失败：$e');
      // 文件坏了就当没记录：宁可回默认折叠，也别让这页打不开
      return {};
    }
  }

  void _saveFolds() {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    try {
      final all = <String, List<String>>{};
      final f = _foldFile;
      if (f.existsSync()) {
        final j = jsonDecode(f.readAsStringSync());
        if (j is Map) {
          for (final e in j.entries) {
            if (e.value is List) {
              all['${e.key}'] = [for (final v in e.value as List) '$v'];
            }
          }
        }
      }
      all[pid] = _collapsed.toList();
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(jsonEncode(all), flush: true);
    } catch (e) {
      agentTrace('warn', '_saveFolds 失败：$e');
      // 写不进去不影响这一次的折叠体验，下次回默认值而已
    }
  }

  // ---- 资料之间的软链接 ----
  //
  // 语法 `[[k004#标题]]`，只取 `#`(`@`) 前面那段当目标。
  // 解析顺序 id → 标题精确 → 标题唯一包含；不做编辑距离模糊，
  // 跳错一篇比跳不过去更烦人。

  String? _resolveId(String head) {
    for (final d in _docs) {
      if (d.id == head) return d.id;
    }
    for (final d in _docs) {
      if (d.title == head) return d.id;
    }
    final fuzzy = [for (final d in _docs) if (d.title.contains(head)) d.id];
    return fuzzy.length == 1 ? fuzzy.first : null;
  }

  void _openTarget(String raw) {
    final head = raw.split('#').first.split('@').first.trim();
    if (head.isEmpty) return;
    final id = _resolveId(head);
    if (id == null) {
      _toast('没有找到「$head」这篇资料');
      return;
    }
    setState(() {
      _sel = id;
      _creating = false;
      _tab = 0;
    });
  }

  /// 扫一遍所有正文，建立反链。
  ///
  /// 全库扫而不是增量索引：资料是几百字到几千字量级、几十篇，
  /// 一次扫的代价远低于维护一套增量索引的复杂度，也不会算错。
  Future<void> _computeBacklinks() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final map = <String, Set<String>>{};
    for (final doc in _docs) {
      try {
        final data = await s.client.readKnowledgeDoc(pid, doc.id);
        final text = '${data['text'] ?? ''}';
        for (final m in RegExp(r'\[\[([^\]]+)\]\]').allMatches(text)) {
          final head = m.group(1)!.split('#').first.split('@').first.trim();
          if (head.isEmpty) continue;
          final target = _resolveId(head);
          if (target != null && target != doc.id) {
            map.putIfAbsent(target, () => <String>{}).add(doc.id);
          }
        }
      } catch (e) {
        agentTrace('warn', '_computeBacklinks 失败：$e');
        // 单篇读失败不影响其它篇的反链
      }
    }
    if (!mounted) return;
    setState(() => _backlinks = map);
  }

  List<KnowledgeDocInfo> _backlinksOf(String docId) {
    final ids = _backlinks[docId];
    if (ids == null || ids.isEmpty) return const [];
    return [for (final d in _docs) if (ids.contains(d.id)) d];
  }

  /// 打开全局共享知识库。读不需要授权，写在那里会弹确认卡。
  Future<void> _openGlobal() async {
    await showDialog<void>(
      context: context,
      builder: (_) => GlobalKnowledgeDialog(state: s),
    );
    // 全局里可能有本项目共享出去的条目，退出后刷新一下列表状态
    if (mounted) _load();
  }

  Future<void> _newGroup() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建分组'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '例如：人物小传 / 地理志 / 行业术语'),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('建立')),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      await s.client.createKnowledgeGroup(pid, name.trim());
      await _load();
    } catch (e) {
      _toast('建组失败：$e');
    }
  }

  Widget _tile(KnowledgeDocInfo d) {
    final sel = d.id == _sel && !_creating;
    final color = switch (d.scope) {
      'global' => T.textFaint,
      'volume' => T.blue,
      'chapter' => T.accent,
      _ => T.green,
    };
    return InkWell(
      onTap: () => setState(() {
        _sel = d.id;
        _creating = false;
        _tab = 0;
      }),
      child: Container(
        padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
        margin: const EdgeInsets.only(bottom: 2),
        decoration: BoxDecoration(
          color: sel ? T.inkSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(T.radiusSm),
          // 左侧细色条 = 所属组的颜色，收起组头后还能看出条目归哪一组
          border: Border(
            left: BorderSide(color: groupColor(d.group, _groups), width: 2),
          ),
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
                    color: d.enabled ? T.green : T.textFaint,
                  ),
                ),
                Expanded(
                  child: Text(d.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(12.5,
                          color: d.enabled ? T.text : T.textFaint,
                          weight: sel ? FontWeight.w600 : FontWeight.w400)),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                MetaChip(d.scopeLabel, color: color),
                const SizedBox(width: 4),
                if (d.always) const MetaChip('常驻', color: T.accent),
                if (d.source == 'agent')
                  const Padding(
                    padding: EdgeInsets.only(left: 4),
                    child: MetaChip('AI 整理', color: T.blue),
                  ),
                if (!d.enabled) ...[
                  const SizedBox(width: 4),
                  const MetaChip('停用', color: T.red),
                ],
                const Spacer(),
                Text('${d.chars} 字', style: ui(9, color: T.textFaint)),
              ],
            ),
            if (d.preview.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 12, top: 4),
                child: Text(d.preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: ui(9.5, color: T.textFaint, height: 1.5)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _right() {
    // 图片库是独立的一类资源，不套「资料详情 / 检索测试」那套 tab
    if (_sel == '__images__') {
      return KnowledgeImagesPanel(state: s);
    }
    return Column(
      children: [
        Container(
          height: 38,
          color: T.bg,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              _tabBtn(0, '资料详情', Icons.description_outlined),
              const SizedBox(width: 4),
              _tabBtn(1, '检索测试', Icons.travel_explore),
              const Spacer(),
              if (_creating)
                Text('新建资料', style: ui(10.5, color: T.accent)),
            ],
          ),
        ),
        const Divider(height: 1, color: T.border),
        Expanded(
          child: _tab == 1
              ? KnowledgeSearchPanel(state: s, chapterId: s.currentChapterId ?? '')
              : (_creating
                  ? _createPanel()
                  : (_sel == null
                      ? const EmptyHint(
                          icon: Icons.touch_app_outlined,
                          title: '选一篇资料',
                        )
                      : KnowledgeDetail(
                          key: ValueKey(_sel),
                          state: s,
                          doc: _docs.firstWhere((d) => d.id == _sel),
                          groups: _groups,
                          onChanged: _load,
                          onOpen: _openTarget,
                          backlinks: _backlinksOf(_sel!),
                          allDocs: _docs,
                          onDeleted: () {
                            setState(() => _sel = null);
                            _load();
                          },
                        ))),
        ),
      ],
    );
  }

  Widget _tabBtn(int index, String label, IconData icon) {
    final active = _tab == index;
    return InkWell(
      onTap: () => setState(() => _tab = index),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: active ? T.accent : Colors.transparent, width: 2),
          ),
        ),
        child: Row(
          children: [
            BrushIcon(icon, size: 14, color: active ? T.accent : T.textFaint),
            const SizedBox(width: 6),
            Text(label,
                style: ui(11.5,
                    color: active ? T.text : T.textDim,
                    weight: active ? FontWeight.w600 : FontWeight.w400)),
          ],
        ),
      ),
    );
  }

  Widget _createPanel() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      children: [
        TextField(
          controller: _newTitle,
          style: ui(15, weight: FontWeight.w600),
          decoration: const InputDecoration(hintText: '标题，如：北境地理志'),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Switch(
              value: _newAlways,
              onChanged: (v) => setState(() => _newAlways = v),
              activeThumbColor: T.accent,
            ),
            const SizedBox(width: 6),
            Text('常驻（每次写作都整篇注入）', style: ui(11, color: T.textDim)),
            const Spacer(),
            PanelButton(label: '取消', onTap: () => setState(() => _creating = false)),
            const SizedBox(width: 6),
            PanelButton(
              label: '保存',
              icon: Icons.check,
              primary: true,
              busy: _busy,
              onTap: _busy ? null : _create,
            ),
          ],
        ),
        const SizedBox(height: 10),
        // 正文按段编辑：粘一篇 600KB 的资料进来时，只有第一段会进 TextField。
        if (_newPages.length > 1) ...[
          Row(
            children: [
              _newPagerBtn(Icons.chevron_left,
                  _newPage > 0 ? () => _newGoPage(_newPage - 1) : null),
              const SizedBox(width: 2),
              Text('第 ${_newPage + 1} / ${_newPages.length} 段',
                  style: ui(10.5, color: T.textDim)),
              const SizedBox(width: 8),
              Text('共 $_newTotalChars 字', style: ui(9.5, color: T.textFaint)),
              const Spacer(),
              Text('分段编辑，保存时自动拼回全文',
                  style: ui(9, color: T.textFaint)),
              const SizedBox(width: 2),
              _newPagerBtn(Icons.chevron_right,
                  _newPage < _newPages.length - 1
                      ? () => _newGoPage(_newPage + 1)
                      : null),
            ],
          ),
          const SizedBox(height: 6),
        ],
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: T.surface,
            borderRadius: BorderRadius.circular(T.radius),
            border: Border.all(color: T.inkLine),
          ),
          // 编辑器自己滚：一段 8000 字按自然高度会把面板撑到上万像素。
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 480),
            child: TextField(
              controller: _newBody,
              maxLines: null,
              minLines: 12,
              style: serif(13.5, height: 1.95),
              inputFormatters: [
                CapPasteFormatter(
                  limit: kPageChars,
                  onOverflow: _absorbNewPaste,
                  pasteThreshold: 2000,
                ),
              ],
              decoration: const InputDecoration(
                border: InputBorder.none,
                filled: false,
                hintText: '粘贴设定',
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
