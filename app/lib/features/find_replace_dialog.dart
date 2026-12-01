import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 查找替换面板。做成浮在正文下方的一条，不是挡住整屏的模态框——
/// 查找的意义是"找到并看到"，挡住正文就没意义了。
Future<void> showFindReplace(BuildContext context, AppState state) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '查找替换',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 120),
    pageBuilder: (_, _, _) => Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 84, left: 24, right: 24),
        child: _FindPanel(state: state),
      ),
    ),
    transitionBuilder: (_, anim, _, child) => FadeTransition(
      opacity: anim,
      child: child,
    ),
  );
}

class _FindPanel extends StatefulWidget {
  const _FindPanel({required this.state});

  final AppState state;

  @override
  State<_FindPanel> createState() => _FindPanelState();
}

class _FindPanelState extends State<_FindPanel> {
  final _find = TextEditingController();
  final _repl = TextEditingController();
  final _findFocus = FocusNode();

  bool _bookScope = false;
  bool _busy = false;
  int _total = 0;
  int _index = 0;
  List<Map<String, dynamic>> _results = const [];

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _find.addListener(_refreshCount);
  }

  @override
  void dispose() {
    _find.dispose();
    _repl.dispose();
    _findFocus.dispose();
    super.dispose();
  }

  void _refreshCount() {
    final q = _find.text;
    if (q.isEmpty) {
      setState(() {
        _total = 0;
        _index = 0;
      });
      return;
    }
    final text = s.editor.text;
    final total = q.allMatches(text).length;
    final sel = s.editor.selection;
    var idx = 0;
    if (sel.isValid && sel.start <= text.length) {
      idx = q.allMatches(text.substring(0, sel.start)).length;
      if (idx < total) idx += 1;
    }
    setState(() {
      _total = total;
      _index = total == 0 ? 0 : (idx == 0 ? 1 : idx);
    });
  }

  /// 章节内跳转：从当前选区往后（或往前）找下一个，找不到就回绕。
  void _jump(int dir) {
    final q = _find.text;
    if (q.isEmpty) return;
    final text = s.editor.text;
    if (text.isEmpty) return;
    final sel = s.editor.selection;
    int idx;
    if (dir > 0) {
      final from = sel.isValid ? sel.end : 0;
      idx = text.indexOf(q, from);
      if (idx < 0) idx = text.indexOf(q);
    } else {
      final from = sel.isValid ? sel.start - 1 : text.length - 1;
      idx = from < 0 ? -1 : text.lastIndexOf(q, from.clamp(0, text.length));
      if (idx < 0) idx = text.lastIndexOf(q);
    }
    if (idx < 0) return;
    s.selectRange(idx, q.length);
    setState(() {
      _total = q.allMatches(text).length;
      _index = q.allMatches(text.substring(0, idx)).length + 1;
    });
  }

  Future<void> _searchBook() async {
    final q = _find.text.trim();
    if (q.isEmpty) return;
    setState(() => _busy = true);
    final (total, hits) = await s.findInBook(q);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _total = total;
      _results = hits;
      _index = hits.isEmpty ? 0 : 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Container(
        width: 560,
        decoration: BoxDecoration(
          color: T.surfaceAlt,
          borderRadius: BorderRadius.circular(T.radius),
          border: Border.all(color: T.inkLine),
          boxShadow: const [
            BoxShadow(color: T.shadow, blurRadius: 22, offset: Offset(0, 10)),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _find,
                    focusNode: _findFocus,
                    autofocus: true,
                    style: ui(12.5),
                    onSubmitted: (_) => _jump(1),
                    decoration: const InputDecoration(
                      hintText: '查找',
                      prefixIcon: BrushIcon(Icons.search, size: 15),
                      prefixIconConstraints:
                          BoxConstraints(minWidth: 30, minHeight: 30),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(_total == 0 ? '无匹配' : '$_index / $_total',
                    style: ui(10.5, color: T.textDim)),
                const SizedBox(width: 4),
                _MiniBtn(
                  icon: Icons.keyboard_arrow_up,
                  tip: '上一个（Shift+Enter）',
                  onTap: _bookScope ? null : () => _jump(-1),
                ),
                _MiniBtn(
                  icon: Icons.keyboard_arrow_down,
                  tip: '下一个（Enter）',
                  onTap: _bookScope ? null : () => _jump(1),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _repl,
                    style: ui(12.5),
                    decoration: const InputDecoration(hintText: '替换为'),
                  ),
                ),
                const SizedBox(width: 8),
                _Action(
                  label: '替换',
                  onTap: () {
                    final q = _find.text;
                    if (q.isEmpty) return;
                    if (_bookScope) {
                      _replaceBook();
                    } else {
                      final n = s.replaceText(q, _repl.text, all: false);
                      s.note(n == 0 ? '没有找到' : '替换了 1 处');
                      _refreshCount();
                    }
                  },
                ),
                const SizedBox(width: 6),
                _Action(
                  label: '全部替换',
                  primary: true,
                  onTap: () {
                    if (_find.text.isEmpty) return;
                    if (_bookScope) {
                      _replaceBook();
                    } else {
                      final n = s.replaceText(_find.text, _repl.text);
                      s.note(n == 0 ? '没有找到' : '替换了 $n 处');
                      _refreshCount();
                    }
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text('作用域', style: ui(10, color: T.textFaint)),
                const SizedBox(width: 8),
                _ScopeChip(
                  label: '当前章节',
                  selected: !_bookScope,
                  onTap: () => setState(() {
                    _bookScope = false;
                    _results = const [];
                    _refreshCount();
                  }),
                ),
                const SizedBox(width: 6),
                _ScopeChip(
                  label: '整本书',
                  selected: _bookScope,
                  onTap: () {
                    setState(() => _bookScope = true);
                    _searchBook();
                  },
                ),
                const Spacer(),
                if (_busy) Text('搜索中…', style: ui(10, color: T.accent)),
                if (!_bookScope)
                  Text('Enter 下一个 · Shift+Enter 上一个',
                      style: ui(9, color: T.textFaint)),
              ],
            ),
            if (_bookScope && _results.isNotEmpty) ...[
              const SizedBox(height: 8),
              const Divider(height: 1, color: T.border),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(top: 4),
                  itemCount: _results.length,
                  itemBuilder: (_, i) {
                    final hit = _results[i];
                    final title = '${hit['title']}';
                    final snippet = '${hit['snippet']}';
                    return InkWell(
                      onTap: () async {
                        final q = _find.text;
                        await s.openChapterAt('${hit['chapter_id']}',
                            (hit['offset'] as num).toInt(), q.length);
                        if (!mounted) return;
                        setState(() => _index = i + 1);
                      },
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding:
                            const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 96,
                              child: Text(title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: ui(10, color: T.accent)),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(snippet,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: ui(10, color: T.textDim)),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _replaceBook() async {
    setState(() => _busy = true);
    final (hits, chapters) =
        await s.replaceInBook(_find.text, _repl.text);
    if (!mounted) return;
    setState(() => _busy = false);
    s.note(hits == 0
        ? '整本书没有找到'
        : '整本书替换 $hits 处，涉及 $chapters 章');
    _searchBook();
  }
}

class _MiniBtn extends StatelessWidget {
  const _MiniBtn({required this.icon, required this.tip, this.onTap});

  final IconData icon;
  final String tip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tip,
      waitDuration: const Duration(milliseconds: 400),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(5),
        child: SizedBox(
          width: 26,
          height: 26,
          child: BrushIcon(icon,
              size: 17,
              color: onTap == null ? T.textFaint : T.textDim),
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({required this.label, required this.onTap, this.primary = false});

  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(T.radiusSm),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: primary ? T.inkSoft : T.surfaceHover,
          borderRadius: BorderRadius.circular(T.radiusSm),
          border: Border.all(color: primary ? T.accent : T.border),
        ),
        child: Text(label,
            style: ui(11,
                color: primary ? T.accent : T.textDim,
                weight: primary ? FontWeight.w600 : FontWeight.w400)),
      ),
    );
  }
}

class _ScopeChip extends StatelessWidget {
  const _ScopeChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? T.inkSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(T.radiusSm),
          border: Border.all(color: selected ? T.accent : T.border),
        ),
        child: Text(label,
            style: ui(10,
                color: selected ? T.accent : T.textDim,
                weight: selected ? FontWeight.w600 : FontWeight.w400)),
      ),
    );
  }
}
