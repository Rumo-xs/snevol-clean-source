import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/group_palette.dart';
import '../core/models.dart';
import '../core/paged_edit.dart';
import '../core/resource_models.dart';
import '../core/theme.dart';
import '../widgets/md_text.dart';
import '../widgets/panel_widgets.dart';
import '../core/ink_icons.dart';
import 'knowledge_history.dart';

/// 一篇资料的详情与编辑。
///
/// 作用域放在最显眼的位置，因为它是「为什么这条资料没进上下文」的唯一答案。
class KnowledgeDetail extends StatefulWidget {
  const KnowledgeDetail({
    super.key,
    required this.state,
    required this.doc,
    required this.onChanged,
    required this.onDeleted,
    this.groups = const [],
    this.onOpen,
    this.backlinks = const [],
    this.allDocs = const [],
  });

  final AppState state;
  final KnowledgeDocInfo doc;
  final Future<void> Function() onChanged;
  final VoidCallback onDeleted;

  /// 已有分组名。只用来给一排快捷芯片 —— 手打组名最容易打出一个新组。
  final List<String> groups;

  /// 点正文里的 `[[k004#标题]]` 时回调。为空则芯片退化成不可点的文字。
  final void Function(String target)? onOpen;

  /// 反向链接：正文里引用了这一篇的其它资料（由父级扫出来）。
  final List<KnowledgeDocInfo> backlinks;

  /// 全部资料，只为「插入引用」那个选择器。
  final List<KnowledgeDocInfo> allDocs;

  @override
  State<KnowledgeDetail> createState() => _KnowledgeDetailState();
}

class _KnowledgeDetailState extends State<KnowledgeDetail> {
  late TextEditingController _title;
  late TextEditingController _tags;
  late TextEditingController _ref;
  late TextEditingController _group;
  late TextEditingController _body;
  String _scope = 'global';
  bool _always = false;
  bool _enabled = true;
  bool _editing = false;
  /// 设置面板常态收起：九成时间在改正文，摊开要占半屏
  bool _settingsOpen = false;
  /// 标签常态是胶囊，点一下才变输入框
  bool _tagEditing = false;
  bool _saving = false;
  bool _loading = true;
  String? _error;
  String? _loadedId;

  AppState get s => widget.state;
  KnowledgeDocInfo get d => widget.doc;

  /// 正文按段编辑：编辑器只承载一段，段与段之间拼起来才是全文。
  ///
  /// 600KB 的中文资料 ≈ 22 万字，整篇塞进一个 `TextField` 会把界面冻住
  /// （Debug 下尤其明显，每帧都要重排 22 万个字符）—— 用户在知识库里粘贴
  /// 大段文本时看到的就是「卡死」。切分与粘贴拦截的实现在
  /// `core/paged_edit.dart`，新建面板也共用同一份。
  List<String> _pages = const [];
  int _page = 0;

  /// 全文当前字数（当前段以编辑器里的实时内容为准）。
  int get _totalChars {
    var n = 0;
    for (var i = 0; i < _pages.length; i++) {
      n += i == _page ? _body.text.length : _pages[i].length;
    }
    return n;
  }

  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: d.title);
    _tags = TextEditingController(text: d.tags.join('，'));
    _ref = TextEditingController(text: d.scopeRef);
    _group = TextEditingController(text: d.group);
    _body = TextEditingController();
    _scope = d.scope;
    _always = d.always;
    _enabled = d.enabled;
    _loadBody();
  }

  @override
  void didUpdateWidget(covariant KnowledgeDetail old) {
    super.didUpdateWidget(old);
    if (old.doc.id != widget.doc.id) {
      _loadedId = null;
      _title.text = d.title;
      _tags.text = d.tags.join('，');
      _ref.text = d.scopeRef;
      _group.text = d.group;
      _scope = d.scope;
      _always = d.always;
      _enabled = d.enabled;
      _editing = false;
      _loadBody();
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _tags.dispose();
    _ref.dispose();
    _group.dispose();
    _body.dispose();
    super.dispose();
  }

  /// 共享到全局：只改标记，**不需要授权**。
  ///
  /// 授权管的是「往公共区写新东西」，这里是「让已有的这一条露出来」，
  /// 内容仍然留在这本书里 —— 所以不弹确认，点一下就切。
  Future<void> _toggleShared() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final next = !d.shared;
    try {
      await s.client.setKnowledgeShared(pid, d.id, next);
      await widget.onChanged();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(next ? '已共享到全局，所有书都能读到；本书内修改即时同步' : '已取消共享'),
          duration: const Duration(seconds: 3)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('切换失败：$e')));
    }
  }

  /// 打开版本历史。恢复之后要把当前正文重新读一遍，否则界面还是旧内容。
  Future<void> _openHistory() async {
    await showDialog<void>(
      context: context,
      builder: (_) => KnowledgeHistoryDialog(
        state: s,
        doc: d,
        onRestored: _loadBody,
      ),
    );
  }

  Future<void> _loadBody() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    setState(() => _loading = true);
    try {
      // 共享来的条目（`~pid/kid`）不属于这本书，本项目的接口读不到它 ——
      // 要走全局库那条路。id 里的 `~` 前缀就是引擎约定的引用形式。
      final data = d.origin == 'ref' || d.id.startsWith('~')
          ? {'text': await s.client.globalKnowledgeText(d.id)}
          : await s.client.readKnowledgeDoc(pid, d.id);
      if (!mounted || _loadedId == d.id) return;
      _loadedId = d.id;
      // 引擎的字段是 `text`（doc + text 两个键）。原来读 `content`，
      // 于是每篇资料的正文都是空的 —— 字数、块数都有，就是看不到字。
      final body = data['text'] ?? data['content'] ?? data['body'];
      final full = body is String ? body : '';
      _pages = splitPages(full);
      _page = 0;
      _body.text = _pages.isEmpty ? '' : _pages.first;
      setState(() => _loading = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  /// 切作用域时必须同时给一个默认范围。
  /// 否则「只对本卷生效」会带着空 ref 存下去 —— 后端会判定为配置不完整而不生效，
  /// 用户看到的是「明明选了本卷却一直没被用上」。
  void _changeScope(String scope) {
    setState(() {
      _scope = scope;
      _ref.text = _defaultRef(scope);
    });
  }

  String _defaultRef(String scope) {
    final p = s.currentProject;
    if (scope == 'volume') return '1';
    if (scope == 'chapter') {
      return (p?.chapters.isNotEmpty ?? false) ? p!.chapters.first.id : '';
    }
    if (scope == 'character') {
      return (p?.characters.isNotEmpty ?? false) ? p!.characters.first.id : '';
    }
    return '';
  }

  /// 切段：把编辑器里的当前段写回 `_pages`，再换另一段。
  ///
  /// 写回这一步不能省 —— 否则「改完第 1 段就翻到第 2 段」会把改动丢掉。
  void _gotoPage(int i) {
    if (_pages.isEmpty) return;
    _pages[_page] = _body.text;
    final next = i.clamp(0, _pages.length - 1);
    if (next == _page) return;
    setState(() {
      _page = next;
      _body.text = _pages[next];
      _body.selection = const TextSelection.collapsed(offset: 0);
    });
  }

  /// 超长粘贴：拆成多段并入 `_pages`，编辑器只留一段。
  ///
  /// 由 [TextField.inputFormatters] 在**文本进入编辑器之前**调用。
  /// 这是关键 —— 等 22 万字进了 `TextField` 再想办法，卡顿已经发生了。
  ///
  /// 返回「编辑器该显示的文本」：
  /// - 当前段是空的（新建资料直接粘）→ 显示粘贴内容的第一段；
  /// - 当前段已有内容 → 内容插到当前段之后，编辑器保持原样（不动用户的稿）。
  String _absorbPaste(String incoming) {
    final parts = splitPages(incoming);
    final empty = _body.text.trim().isEmpty;
    // formatter 在输入处理中同步执行，这里 setState 会撞到「build 期间改状态」；
    // 推到下一帧，让分页条与字数跟着更新。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
    if (empty) {
      _pages = [
        if (_pages.isEmpty) ...[
          parts.first,
          ...parts.skip(1),
        ] else ...[
          for (var i = 0; i < _pages.length; i++) i == _page ? parts.first : _pages[i],
          ...parts.skip(1),
        ]
      ];
      return parts.first;
    }
    _pages = [..._pages]..insertAll(_page + 1, parts);
    return _body.text;
  }

  /// 段导航。600KB 的资料有 28 段，没有它就只能在编辑器里滚几万像素。
  /// 悬浮分页胶囊。只留「‹ 2/5 ›」——字数、说明那些字在这里不值那几个像素。
  Widget _pagerFloat() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
      decoration: BoxDecoration(
        color: T.surface.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: T.inkLine),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.10),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _pagerBtn(Icons.chevron_left,
              _page > 0 ? () => _gotoPage(_page - 1) : null),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text('${_page + 1}/${_pages.length}',
                style: ui(9.5, color: T.textDim)),
          ),
          _pagerBtn(Icons.chevron_right,
              _page < _pages.length - 1 ? () => _gotoPage(_page + 1) : null),
        ],
      ),
    );
  }

  Widget _pagerBtn(IconData icon, VoidCallback? onTap) => InkWell(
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

  static String _fmtNum(int n) {
    if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)} 万';
    return '$n';
  }

  /// 进出编辑态。
  ///
  /// 两个方向都必须把编辑器对齐到**当前段**：
  /// - 进编辑：只读态可能已经翻到第 5 段，而 `_body` 还停在第 0 段；
  /// - 退出（放弃）：编辑器里那半截没保存的改动要丢掉，回到 `_pages`。
  void _toggleEditing() {
    setState(() {
      _editing = !_editing;
      if (_pages.isNotEmpty) {
        _page = _page.clamp(0, _pages.length - 1);
      }
      _body.text = _pages.isEmpty ? '' : _pages[_page];
      _body.selection = const TextSelection.collapsed(offset: 0);
    });
  }

  Future<void> _save() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    if (_scope != 'global' && _ref.text.trim().isEmpty) {
      setState(() => _error = '选了作用域就要指定范围（卷号 / 章节 / 角色），否则这条资料不会生效');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final patch = <String, dynamic>{
        'title': _title.text.trim(),
        'scope': _scope,
        'scope_ref': _scope == 'global' ? '' : _ref.text.trim(),
        'group': _group.text.trim(),
        'tags': _tags.text
            .split(RegExp(r'[,，\s]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
        'always': _always,
        'enabled': _enabled,
      };
      if (_editing) {
        // 当前段的编辑还没写回 `_pages`，直接 `_body.text` 上传只会存下最后一段。
        if (_pages.isNotEmpty) _pages[_page] = _body.text;
        patch['content'] = _pages.join();
      }
      await s.client.updateKnowledgeDoc(pid, d.id, patch);
      _editing = false;
      await widget.onChanged();
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _delete() async {
    final pid = s.currentProject?.id;
    if (pid == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('删除资料', style: ui(14, weight: FontWeight.w600)),
        content: Text('《${d.title}》会从知识库移除，原文副本一并删除。这个动作不可撤销。',
            style: ui(12, color: T.textDim, height: 1.7)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除', style: ui(12, color: T.red)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await s.client.deleteKnowledgeDoc(pid, d.id);
      // 删掉之后这一页可能已经不在树上（父级切走了），先确认再回调
      if (!mounted) return;
      widget.onDeleted();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    // **正文是主体，其余一切都该让位。**
    //
    // 上一版把设置区塞进 Column 的 Flexible，一展开就把正文压掉四成；
    // 分页条也占了一整行 —— 两样加起来，正文框只剩半屏。
    // 现在：正文铺满，设置以半遮盖浮层压在上面（用完即走），
    // 分页做成右下角悬浮胶囊，不占任何布局高度。
    return Stack(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _bar(),
            const Divider(height: 1, color: T.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_error != null) _errorBox(),
                  _titleRow(),
                ],
              ),
            ),
            // 设置只剩一行触发条：不展开时它只占 24px
            _foldHeader(),
            // 正文：剩下的全是它
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
                child: _contentBox(),
              ),
            ),
          ],
        ),
        if (_settingsOpen) _settingsOverlay(),
      ],
    );
  }

  /// 半遮盖浮层：正文保持原样，设置压在上层，点空白处收起。
  ///
  /// 用覆盖而不是挤压 —— 布局不该因为「看一眼设置」而整体重排，
  /// 那种跳动比浮层本身更打断注意力。
  Widget _settingsOverlay() {
    return Positioned.fill(
      child: Stack(
        children: [
          // 遮罩：很淡，但要能吞掉点击
          Positioned.fill(
            child: GestureDetector(
              onTap: () => setState(() => _settingsOpen = false),
              child: Container(color: T.bg.withValues(alpha: 0.72)),
            ),
          ),
          Positioned(
            left: 18,
            right: 18,
            top: 44,
            bottom: 24,
            child: Container(
              decoration: BoxDecoration(
                color: T.surface,
                borderRadius: BorderRadius.circular(T.radius + 2),
                border: Border.all(color: T.inkLine),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.16),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 浮层自己的标题条：收起按钮放这儿，别让人去猜点哪儿关
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
                    child: Row(
                      children: [
                        Text('资料设置',
                            style: ui(11, weight: FontWeight.w600)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(_settingsSummary(),
                              style: ui(9.5, color: T.textFaint),
                              overflow: TextOverflow.ellipsis),
                        ),
                        InkWell(
                          onTap: () =>
                              setState(() => _settingsOpen = false),
                          borderRadius: BorderRadius.circular(999),
                          child: const Padding(
                            padding: EdgeInsets.all(5),
                            child: Icon(Icons.close, size: 14),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: T.border),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _settings(),
                          // 谁引用了这篇：次要信息，收在设置里而不是正文上方
                          if (widget.backlinks.isNotEmpty) ...[
                            const SizedBox(height: 14),
                            _backlinksBox(),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }


  /// 折叠区的壳。设置那一坨常态收起来 —— 改稿时九成时间在用正文，
  /// 而它摊开要占掉半屏（作用域/范围/分组/标签/两个开关）。
  /// 收起来时留一行摘要，让人一眼知道「现在是什么状态」。
  /// 一行触发条。常态只有它，24px 高。
  Widget _foldHeader() {
    return InkWell(
      onTap: () => setState(() => _settingsOpen = true),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 4),
        child: Row(
          children: [
            Icon(Icons.tune, size: 12, color: T.textFaint),
            const SizedBox(width: 5),
            Text('资料设置', style: ui(9.5, color: T.textDim)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(_settingsSummary(),
                  style: ui(9, color: T.textFaint),
                  overflow: TextOverflow.ellipsis),
            ),
            Icon(Icons.chevron_right, size: 13, color: T.textFaint),
          ],
        ),
      ),
    );
  }

  /// 折叠时那一行：作用域 / 分组 / 常驻，三个最该被看见的状态
  String _settingsSummary() {
    final scope = switch (_scope) {
      'volume' => '仅第 ${_ref.text.isEmpty ? "?" : _ref.text} 卷',
      'chapter' => '仅 ${_ref.text.isEmpty ? "?" : _ref.text}',
      'character' => '跟 ${_ref.text.isEmpty ? "?" : _ref.text} 走',
      _ => '全书通用',
    };
    return [
      scope,
      _group.text.trim().isEmpty ? '未分组' : _group.text.trim(),
      if (_always) '常驻',
      if (!_enabled) '已停用',
    ].join(' · ');
  }

  Widget _bar() {
    // 与左栏同一个取色函数：这一篇属于哪个组，顶部就是那个颜色
    final gc = groupColor(d.group, widget.groups);
    return Container(
      height: 42,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: T.surface,
        border: Border(left: BorderSide(color: gc, width: 3)),
      ),
      child: Row(
        children: [
          if (d.group.isNotEmpty) ...[
            MetaChip(d.group, color: gc),
            const SizedBox(width: 8),
          ],
          MetaChip(d.id, color: T.textFaint),
          const SizedBox(width: 8),
          MetaChip('${d.chars} 字 / ${d.chunks} 块', color: T.blue),
          const SizedBox(width: 8),
          if (d.source == 'agent')
            const MetaChip('AI 整理', color: T.blue)
          else if (d.source == 'file')
            const MetaChip('导入', color: T.green)
          else
            const MetaChip('手写', color: T.textFaint),
          const Spacer(),
          // 一行五个按钮：用 compact，标签行才有地方喘气。
          // 「共享到全局」太长会把整行推到右边，缩成「共享」语义不变。
          PanelButton(
            label: widget.doc.shared ? '已共享' : '共享',
            icon: widget.doc.shared ? Icons.public : Icons.public_off,
            size: PanelSize.compact,
            onTap: _toggleShared,
          ),
          const SizedBox(width: 5),
          PanelButton(
            label: '历史',
            icon: Icons.history,
            size: PanelSize.compact,
            onTap: _openHistory,
          ),
          const SizedBox(width: 5),
          PanelButton(
            label: _editing ? '放弃' : '编辑',
            icon: _editing ? Icons.undo : Icons.edit_outlined,
            size: PanelSize.compact,
            onTap: _toggleEditing,
          ),
          const SizedBox(width: 5),
          PanelButton(
            label: _saving ? '保存中' : '保存',
            icon: Icons.check,
            primary: true,
            size: PanelSize.compact,
            busy: _saving,
            onTap: _saving ? null : _save,
          ),
          const SizedBox(width: 5),
          PanelButton(
            label: '删除',
            icon: Icons.delete_outline,
            danger: true,
            size: PanelSize.compact,
            onTap: _delete,
          ),
        ],
      ),
    );
  }

  Widget _errorBox() {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: T.red.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(T.radiusSm),
        border: Border.all(color: T.red.withValues(alpha: 0.4)),
      ),
      child: Text(_error!, style: ui(11, color: T.red)),
    );
  }

  Widget _titleRow() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _title,
          style: ui(16, weight: FontWeight.w600),
          decoration: const InputDecoration(
            hintText: '资料标题',
            contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          ),
        ),
        const SizedBox(height: 8),
        // 标签：**常态是胶囊，点一下才进输入态。**
        // 以前常驻一个带描边的 TextField，空着也占一行、还比旁边的控件重，
        // 看上去像必填项。按 Refactoring UI 的说法：常态应该是"内容"，
        // 编辑态才是"控件"—— 两者不该长得一样。
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text('标签', style: ui(10.5, color: T.textFaint)),
            const SizedBox(width: 8),
            Expanded(
              child: _tagEditing
                  ? TextField(
                      controller: _tags,
                      autofocus: true,
                      style: ui(11.5),
                      onSubmitted: (_) =>
                          setState(() => _tagEditing = false),
                      onTapOutside: (_) =>
                          setState(() => _tagEditing = false),
                      decoration: const InputDecoration(
                        hintText: '用逗号分隔，如：王朝，地理',
                        isDense: true,
                        filled: true,
                        fillColor: T.surfaceAlt,
                        contentPadding:
                            EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.all(Radius.circular(5)),
                          borderSide: BorderSide(color: T.inkLine),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.all(Radius.circular(5)),
                          borderSide: BorderSide(color: T.inkLine),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.all(Radius.circular(5)),
                          borderSide: BorderSide(color: T.accent),
                        ),
                      ),
                    )
                  : InkWell(
                      onTap: () => setState(() => _tagEditing = true),
                      borderRadius: BorderRadius.circular(999),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            for (final t in _tagList()) _tagPill(t),
                            _tagPill(null),
                          ],
                        ),
                      ),
                    ),
            ),
          ],
        ),
        if (d.origin.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('来源：${d.origin}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(9.5, color: T.textFaint)),
          ),
      ],
    );
  }

  Widget _settings() {
    final project = s.currentProject;
    final chapters = project?.chapters ?? const [];
    final chars = project?.characters ?? const [];
    // 浮层本身就是白卡片，这里不再套第二层边框 ——
    // 双框叠在一起会让整块看着"陷进去"，层次反而更乱。
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const FieldLabel('作用域', hint: '决定这条资料在哪一章会被考虑'),
                    _dropdown(
                      const [
                        ('global', '全书通用'),
                        ('volume', '仅某一卷'),
                        ('chapter', '仅某一章'),
                        ('character', '跟某个角色走'),
                      ],
                      _scope,
                      _changeScope,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(child: _scopeTarget(chapters, chars)),
            ],
          ),
          const SizedBox(height: 12),
          const FieldLabel('分组', hint: '左边清单按它折叠；留空就是「未分组」'),
          const SizedBox(height: 4),
          TextField(
            controller: _group,
            style: ui(12.5),
            // 输入时要重画下面的芯片高亮，否则点了半天看不出选没选中
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              hintText: '未分组',
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            ),
          ),
          if (widget.groups.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [for (final g in widget.groups) _groupChip(g)],
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              _switchRow('启用', '', _enabled,
                  (v) => setState(() => _enabled = v)),
              const SizedBox(width: 18),
              _switchRow('常驻', '', _always,
                  (v) => setState(() => _always = v)),
            ],
          ),
        ],
    );
  }

  /// 已存在的分组：点一下填进去，再点一下清空。
  /// 没有这个，用户手打「人物小传」和「人物小传 」就是两个组。
  Widget _groupChip(String name) {
    final on = _group.text.trim() == name;
    return InkWell(
      onTap: () => setState(() => _group.text = on ? '' : name),
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: on ? T.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: on ? T.accent : T.border),
        ),
        child: Text(name, style: ui(10.5, color: on ? T.accent : T.textDim)),
      ),
    );
  }

  Widget _scopeTarget(List<ChapterInfo> chapters, List<CharacterInfo> chars) {
    if (_scope == 'global') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const FieldLabel('范围', hint: '全书都可见'),
          Container(
            height: 38,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: T.surfaceAlt,
              borderRadius: BorderRadius.circular(T.radiusSm),
              border: Border.all(color: T.inkLine),
            ),
            child: Text('不限定', style: ui(12, color: T.textFaint)),
          ),
        ],
      );
    }

    // 有现成的章节/角色就用下拉，避免让人手打 id 打错
    final options = <String>[];
    var label = '编号';
    var hint = '';
    if (_scope == 'volume') {
      label = '卷号';
      hint = '如 1';
      final max = chapters.isEmpty ? 1 : chapters.length;
      for (var i = 1; i <= (max < 12 ? 12 : max); i++) {
        options.add('$i');
      }
    } else if (_scope == 'chapter') {
      label = '章节';
      for (final c in chapters) {
        options.add(c.id);
      }
    } else {
      label = '角色';
      for (final c in chars) {
        options.add(c.id);
      }
    }

    if (options.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FieldLabel(label, hint: hint),
          TextField(
            controller: _ref,
            style: ui(12),
            decoration: InputDecoration(
              hintText: hint,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
          ),
        ],
      );
    }
    final value = options.contains(_ref.text) ? _ref.text : options.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FieldLabel(label),
        _dropdown(
          [for (final o in options) (o, o)],
          value,
          (v) => setState(() => _ref.text = v),
        ),
      ],
    );
  }

  /// 受控下拉。不用 DropdownButtonFormField：它的 initialValue 只在首帧生效，
  /// 切换作用域后显示会停在旧值。
  Widget _dropdown(List<(String, String)> options, String value,
      ValueChanged<String> onChanged) {
    final safe = options.any((o) => o.$1 == value) ? value : options.first.$1;
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        color: T.surfaceAlt,
        borderRadius: BorderRadius.circular(T.radiusSm),
        border: Border.all(color: T.inkLine),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: safe,
          isExpanded: true,
          isDense: true,
          dropdownColor: T.surfaceAlt,
          style: ui(12),
          icon: const BrushIcon(Icons.expand_more, size: 16, color: T.textFaint),
          items: [
            for (final (v, label) in options)
              DropdownMenuItem(value: v, child: Text(label, style: ui(12))),
          ],
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }

  Widget _switchRow(String title, String hint, bool value, ValueChanged<bool> onChanged) {
    return Expanded(
      child: Row(
        children: [
          SizedBox(
            height: 24,
            width: 34,
            child: FittedBox(
              fit: BoxFit.contain,
              child: Switch(
                value: value,
                onChanged: onChanged,
                activeThumbColor: T.accent,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: ui(11.5, color: T.text)),
                if (hint.isNotEmpty)
                  Text(hint, style: ui(9, color: T.textFaint, height: 1.4)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 插入 `[[id#标题]]`。手打 id 不现实，这是唯一的正常入口。
  ///
  /// 用 `#` 而不是 `|` 做显示名分隔：`MdText` 的芯片本来就取 `#` 后面那段，
  /// 直接复用，渲染层一行都不用改。
  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 3)),
    );
  }

  Future<void> _insertLink() async {
    final others = [for (final x in widget.allDocs) if (x.id != widget.doc.id) x];
    if (others.isEmpty) {
      _toast('库里只有这一篇，没有可指向的目标');
      return;
    }
    final picked = await showDialog<KnowledgeDocInfo>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('插入引用'),
        content: SizedBox(
          width: 480,
          height: 380,
          child: ListView(
            children: [
              for (final x in others)
                ListTile(
                  dense: true,
                  title: Text(x.title.isEmpty ? x.id : x.title),
                  subtitle: Text(x.group.isEmpty ? x.id : '${x.group} · ${x.id}',
                      style: ui(10, color: T.textFaint)),
                  onTap: () => Navigator.pop(ctx, x),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
        ],
      ),
    );
    if (picked == null || !mounted) return;

    final token = '[[${picked.id}#${picked.title.isEmpty ? picked.id : picked.title}]]';
    final text = _body.text;
    final sel = _body.selection;
    if (sel.isValid && sel.start >= 0 && sel.start <= text.length) {
      _body.text = text.replaceRange(sel.start, sel.end, token);
      _body.selection = TextSelection.collapsed(offset: sel.start + token.length);
    } else {
      _body.text = text + token;
      _body.selection = TextSelection.collapsed(offset: _body.text.length);
    }
    setState(() {});
    _toast('已插入，记得保存');
  }

  /// 反向链接：谁引用了这一篇。
  ///
  /// 「相互指向」靠它成立 —— 只在 A 里写了 `[[B]]`，打开 B 也能看见 A。
  Widget _backlinksBox() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(T.radius),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('被 ${widget.backlinks.length} 篇引用',
              style: ui(10.5, color: T.textFaint)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final b in widget.backlinks)
                InkWell(
                  onTap: () => widget.onOpen?.call(b.id),
                  borderRadius: BorderRadius.circular(T.radiusSm),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: T.surfaceAlt,
                      borderRadius: BorderRadius.circular(T.radiusSm),
                      border: Border.all(color: T.inkLine),
                    ),
                    child: Text(b.title.isEmpty ? b.id : b.title,
                        style: ui(11, color: T.accent)),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }


  /// 标签拆开（中英文逗号都认）
  List<String> _tagList() => [
        for (final t in _tags.text.split(RegExp(r'[,，]')))
          if (t.trim().isNotEmpty) t.trim()
      ];

  /// 一颗胶囊。传 null 画那个「+」。
  Widget _tagPill(String? text) {
    final add = text == null;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: add ? Colors.transparent : T.surfaceAlt,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: add ? T.border : T.inkLine),
      ),
      child: Text(
        add ? '+ 添加' : text,
        style: ui(10, color: add ? T.textFaint : T.textDim),
      ),
    );
  }

  Widget _contentBox() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text('正文', style: ui(12, weight: FontWeight.w600)),
            const SizedBox(width: 8),
            Text(_editing ? '编辑中，保存后重新分块' : '只读',
                style: ui(9.5, color: _editing ? T.accent : T.textFaint)),
            const Spacer(),
            // 字数挪到标题行右侧：它有用，但不值一整行
            if (_pages.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text('${_fmtNum(_totalChars)} 字',
                    style: ui(9, color: T.textFaint)),
              ),
            if (_editing)
              TextButton.icon(
                onPressed: _insertLink,
                icon: const Icon(Icons.link, size: 13),
                label: Text('插入引用', style: ui(10.5)),
                style: TextButton.styleFrom(
                  minimumSize: Size.zero,
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            if (_loading) Text('读取中…', style: ui(10, color: T.textFaint)),
          ],
        ),
        const SizedBox(height: 7),
        // 正文：吃掉剩余高度，自己滚。
        // 以前是「固定上限 + 外层 ListView 撑高」，内容一长整页跟着变高，
        // 底下的分页条就滑出视口 —— 而长文档只有这一个导航手段。
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: Container(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
            decoration: BoxDecoration(
              color: T.surface,
              borderRadius: BorderRadius.circular(T.radius),
              border: Border.all(color: T.inkLine),
            ),
            // 正文限宽居中：右栏能有一千多像素宽，中文一行排到 70 字以上，
            // 眼睛回溯时会串行。660 在 14.2 号字下约 45 字/行。
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 660),
                child: _editing
                    ? TextField(
                        controller: _body,
                        maxLines: null,
                        minLines: null,
                        // 撑满父级给的剩余高度，超出部分编辑器内部滚
                        expands: true,
                        textAlignVertical: TextAlignVertical.top,
                        style: serif(14.2, height: 1.95),
                        // **超长粘贴挡在编辑器之外**：formatter 在文本进入
                        // EditableText 之前执行，返回什么就显示什么。
                        // 22 万字直接进 TextField 会冻住整个界面。
                        inputFormatters: [
                          CapPasteFormatter(
                            limit: kPageChars,
                            onOverflow: _absorbPaste,
                            pasteThreshold: 2000,
                          ),
                        ],
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          filled: false,
                          hintText: '正文…',
                          contentPadding: EdgeInsets.zero,
                        ),
                      )
                    // 只读态也只渲染**当前段**：600KB 的 markdown 一次性过
                    // MdText 的正则与布局，同样会把界面拖死。
                    : SingleChildScrollView(
                        child: MdText(
                          _loading || _pages.isEmpty ? '' : _pages[_page],
                          style: serif(14.2, height: 1.95),
                          onLink: widget.onOpen,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // 分页做成悬浮胶囊：长文档唯一的导航，但不该占布局高度
              if (_pages.length > 1)
                Positioned(right: 10, bottom: 10, child: _pagerFloat()),
            ],
          ),
        ),
      ],
    );
  }
}
