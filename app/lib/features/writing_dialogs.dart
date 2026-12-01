import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/native_bridge.dart';
import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 改写 / 续写 / 导入的界面。
///
/// **故事档案 / 改写本章 / 续写规划 三个入口已下线** —— 写作台「更多」不再有这三项。
/// 理由：这三件事在会话里让 Agent 直接做更好，它能带着上下文、连着改几章、
/// 中途还能问你要不要调整；写成固定对话框，选项就死在表单里了。
///
/// 代码保留未删：里面的上下文组装与参数校验还有参考价值，将来做成 Agent 工具时能直接搬。
/// `showImportDialog` 仍在用（书架 / 欢迎页）。

///
/// 三个面板都遵守同一条：模型产出只是"稿"，最终落盘必须人来点。

const _levels = <String, String>{
  'polish': '润色',
  'rewrite': '重写',
  'restructure': '重构',
};

String _modelRef(AppState state) {
  final m = state.activeModel ?? '';
  // 用户要求改写/续写走 ds；当前选的不是 deepseek 时强制切过去
  if (m.toLowerCase().contains('deepseek')) return m;
  return 'jethub/buddy/deepseek-v4.1-flash';
}

// ---------------- 导入 ----------------

Future<void> showImportDialog(BuildContext context, AppState state) async {
  final path = TextEditingController();
  Map<String, dynamic>? preview;
  var busy = false;
  String? error;
  late StateSetter setLocalRef;

  // 对话框关掉之后这个监听还在的话，下一次拖文件会打到已经 dispose 的
  // StatefulBuilder 上：setState() called after dispose()。用这个闸门挡掉。
  var alive = true;

  void setBoth(VoidCallback fn) {
    if (!alive) return;
    setLocalRef(fn);
  }

  Future<void> runPreview(String p) async {
    if (p.trim().isEmpty || !alive) return;
    setBoth(() {
      busy = true;
      error = null;
    });
    try {
      final got = await state.client.importPreview(p.trim());
      setBoth(() => preview = got);
    } catch (e) {
      setBoth(() => error = '$e');
    } finally {
      setBoth(() => busy = false);
    }
  }

  // 拖进来的文件：直接填进输入框并开始解析
  void onDrop() {
    final p = droppedFile.value;
    if (p == null) return;
    path.text = p;
    runPreview(p);
  }

  droppedFile.addListener(onDrop);
  try {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            setLocalRef = setLocal;
            return AlertDialog(
              backgroundColor: T.surfaceAlt,
              title: Text('导入电子书', style: ui(14, weight: FontWeight.w600)),              content: SizedBox(
                width: 580,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 拖放区
                    Container(
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      decoration: BoxDecoration(
                        color: T.bg,
                        borderRadius: BorderRadius.circular(T.radiusSm),
                        border: Border.all(
                            color: T.border, style: BorderStyle.solid),
                      ),
                      child: Column(
                        children: [
                          const BrushIcon(Icons.file_download_outlined,
                              size: 22, color: T.textFaint),
                          const SizedBox(height: 6),
                          Text('把 .txt / .md / .epub / .docx 拖进窗口',
                              style: ui(11, color: T.textDim)),
                          Text('或者用下面的按钮选',
                              style: ui(9.5, color: T.textFaint)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: path,
                            style: ui(12),
                            decoration: const InputDecoration(
                                hintText: r'文件完整路径'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: busy
                              ? null
                              : () async {
                                  final got = await pickEbookFile();
                                  if (got == null || !ctx.mounted) return;
                                  path.text = got;
                                  await runPreview(got);
                                },
                          icon: const BrushIcon(Icons.folder_open, size: 15,
                              color: T.textDim),
                          label: Text('选择文件',
                              style: ui(11.5, color: T.textDim)),
                          style: OutlinedButton.styleFrom(
                            side: const BorderSide(color: T.border),
                            shape: RoundedRectangleBorder(
                                borderRadius:
                                    BorderRadius.circular(T.radiusSm)),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        TextButton(
                          onPressed: busy ? null : () => runPreview(path.text),
                          child:
                              Text('预览拆章', style: ui(11.5, color: T.accent)),
                        ),
                        if (busy) Text('解析中…', style: ui(10, color: T.textFaint)),
                        const Spacer(),
                        if (preview != null)
                          Text(
                              '${preview!['count']} 章 · ${preview!['total_chars']} 字 · ${preview!['encoding']}',
                              style: ui(10, color: T.textDim)),
                      ],
                    ),
                    if (error != null)
                      Text(error!, style: ui(10.5, color: T.red)),
                    if (preview != null) ...[
                      const Divider(height: 1, color: T.border),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 240),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: (preview!['chapters'] as List).length,
                          itemBuilder: (_, i) {
                            final ch = (preview!['chapters'] as List)[i] as Map;
                            return Padding(
                              padding: const EdgeInsets.symmetric(
                                  vertical: 4, horizontal: 2),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 170,
                                    child: Text('${ch['title']}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: ui(11, color: T.textDim)),
                                  ),
                                  Expanded(
                                    child: Text('${ch['first_line']}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: ui(10, color: T.textFaint)),
                                  ),
                                  Text('${ch['chars']}',
                                      style: ui(9.5, color: T.textFaint)),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
                TextButton(
                  onPressed: preview == null || busy
                      ? null
                      : () async {
                          setLocal(() => busy = true);
                          try {
                            final got =
                                await state.client.importCommit(path.text.trim());
                            // 引擎给 project_id；老引擎只给 project 对象。两种都要认，
                            // 硬 cast 会在少字段时抛「Null is not a subtype of String」。
                            final pid = '${got['project_id'] ??
                                (got['project'] as Map?)?['id'] ??
                                ''}';
                            if (pid.isEmpty) {
                              throw StateError('引擎没有返回书 id');
                            }
                            await state.loadProjects();
                            await state.openProject(pid);
                            if (ctx.mounted) Navigator.pop(ctx);
                            state.note('已导入 ${got['chapters']} 章');
                          } catch (e) {
                            setLocal(() {
                              busy = false;
                              error = '$e';
                            });
                          }
                        },
                  child: Text('确认导入',
                      style: ui(12, color: T.accent, weight: FontWeight.w600)),
                ),
              ],
            );
          },
        );
      },
    );
  } finally {
    alive = false;
    droppedFile.removeListener(onDrop);
  }
}

// ---------------- 改写 ----------------

Future<void> showRewriteDialog(BuildContext context, AppState state) async {
  final pid = state.currentProject?.id;
  final cid = state.currentChapterId;
  if (pid == null || cid == null) return;

  List<Map<String, dynamic>> spans = const [];
  var level = 'rewrite';
  var from = 1;
  var to = 8;
  var busy = false;
  String? error;
  Map<String, dynamic>? rev;
  final accepted = <String>{};

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) {
        if (spans.isEmpty && !busy && error == null) {
          setLocal(() => busy = true);
          state.client.chapterSpans(pid, cid).then((got) {
            if (!ctx.mounted) return;
            setLocal(() {
              spans = got;
              busy = false;
              to = got.length < 8 ? got.length : 8;
            });
          }).catchError((Object e) {
            if (ctx.mounted) {
              setLocal(() {
                busy = false;
                error = '$e';
              });
            }
          });
        }

        final items = (rev?['items'] as List?)?.cast<Map>() ?? const [];
        return AlertDialog(
          backgroundColor: T.surfaceAlt,
          title: Row(
            children: [
              Text('改写本章', style: ui(14, weight: FontWeight.w600)),
              const Spacer(),
              Text('${spans.length} 段', style: ui(10, color: T.textFaint)),
            ],
          ),
          content: SizedBox(
            width: 720,
            height: 520,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text('强度', style: ui(10.5, color: T.textFaint)),
                    const SizedBox(width: 6),
                    for (final e in _levels.entries) ...[
                      _Chip(
                        label: e.value,
                        selected: level == e.key,
                        onTap: () => setLocal(() => level = e.key),
                      ),
                      const SizedBox(width: 4),
                    ],
                    const SizedBox(width: 14),
                    Text('段落', style: ui(10.5, color: T.textFaint)),
                    const SizedBox(width: 6),
                    _NumBox(
                      value: from,
                      onChanged: (v) => setLocal(() => from = v),
                    ),
                    Text(' – ', style: ui(10.5, color: T.textFaint)),
                    _NumBox(
                      value: to,
                      onChanged: (v) => setLocal(() => to = v),
                    ),
                    const Spacer(),
                    if (busy)
                      Text('生成中…', style: ui(10, color: T.accent))
                    else
                      TextButton(
                        onPressed: spans.isEmpty
                            ? null
                            : () async {
                                final ids = spans
                                    .where((s) =>
                                        (s['index'] as num).toInt() >= from &&
                                        (s['index'] as num).toInt() <= to)
                                    .map((s) => '${s['id']}')
                                    .toList();
                                if (ids.isEmpty) return;
                                setLocal(() {
                                  busy = true;
                                  error = null;
                                });
                                try {
                                  final got = await state.client.rewriteSpans(
                                      pid, cid,
                                      spanIds: ids,
                                      level: level,
                                      model: _modelRef(state));
                                  setLocal(() {
                                    rev = got['revision'] as Map<String, dynamic>;
                                    accepted
                                      ..clear()
                                      ..addAll(((rev!['items'] as List))
                                          .map((e) => '${(e as Map)['id']}'));
                                  });
                                } catch (e) {
                                  setLocal(() => error = '$e');
                                } finally {
                                  setLocal(() => busy = false);
                                }
                              },
                        child: Text('生成改写',
                            style: ui(11.5, color: T.accent)),
                      ),
                  ],
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(error!, style: ui(10.5, color: T.red)),
                  ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: T.border),
                Expanded(
                  child: items.isEmpty
                      ? Center(
                          child: Text(
                              spans.isEmpty
                                  ? '正在读取段落…'
                                  : '选好范围和强度，点「生成改写」',
                              style: ui(11, color: T.textFaint)))
                      : ListView.builder(
                          itemCount: items.length,
                          itemBuilder: (_, i) {
                            final it = items[i];
                            final id = '${it['id']}';
                            final on = accepted.contains(id);
                            return Container(
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: on ? T.surfaceHover : Colors.transparent,
                                borderRadius:
                                    BorderRadius.circular(T.radiusSm),
                                border: Border.all(color: T.inkLine),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    children: [
                                      Checkbox(
                                        value: on,
                                        visualDensity: VisualDensity.compact,
                                        onChanged: (v) => setLocal(() {
                                          if (v == true) {
                                            accepted.add(id);
                                          } else {
                                            accepted.remove(id);
                                          }
                                        }),
                                      ),
                                      Text('第 ${i + 1} 段',
                                          style:
                                              ui(10, color: T.textFaint)),
                                    ],
                                  ),
                                  Text('${it['before']}',
                                      style: ui(11, color: T.textFaint)),
                                  const SizedBox(height: 4),
                                  Text('${it['after']}',
                                      style: ui(11.5, color: T.text)),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
            TextButton(
              onPressed: rev == null || accepted.isEmpty
                  ? null
                  : () async {
                      try {
                        final got = await state.client.applyRewrite(pid, cid,
                            revision: '${rev!['id']}',
                            spanIds: accepted.toList());
                        await state.openChapter(cid);
                        if (ctx.mounted) Navigator.pop(ctx);
                        state.note(
                            '已应用 ${(got['applied'] as List).length} 段'
                            '${(got['conflicts'] as List).isEmpty ? '' : '，${(got['conflicts'] as List).length} 段冲突未应用'}');
                      } catch (e) {
                        setLocal(() => error = '$e');
                      }
                    },
              child: Text('应用选中',
                  style: ui(12, color: T.accent, weight: FontWeight.w600)),
            ),
          ],
        );
      },
    ),
  );
}

// ---------------- 续写 ----------------

Future<void> showContinueDialog(BuildContext context, AppState state) async {
  final pid = state.currentProject?.id;
  if (pid == null) return;

  var count = 3;
  var busy = false;
  String? error;
  Map<String, dynamic>? plan;
  final writing = <int>{};

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) {
        final chapters =
            ((plan?['chapters'] as List?) ?? const []).cast<Map>();
        return AlertDialog(
          backgroundColor: T.surfaceAlt,
          title: Text('续写规划', style: ui(14, weight: FontWeight.w600)),
          content: SizedBox(
            width: 680,
            height: 460,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text('先规划', style: ui(10.5, color: T.textFaint)),
                    const SizedBox(width: 6),
                    _NumBox(
                      value: count,
                      min: 1,
                      max: 8,
                      onChanged: (v) => setLocal(() => count = v),
                    ),
                    Text(' 章', style: ui(10.5, color: T.textFaint)),
                    const Spacer(),
                    if (busy)
                      Text('生成中…', style: ui(10, color: T.accent))
                    else
                      TextButton(
                        onPressed: () async {
                          setLocal(() {
                            busy = true;
                            error = null;
                          });
                          try {
                            final got = await state.client.continuePlan(pid,
                                count: count, model: _modelRef(state));
                            setLocal(() => plan = got['plan'] as Map<String, dynamic>);
                          } catch (e) {
                            setLocal(() => error = '$e');
                          } finally {
                            setLocal(() => busy = false);
                          }
                        },
                        child: Text('生成规划',
                            style: ui(11.5, color: T.accent)),
                      ),
                  ],
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(error!, style: ui(10.5, color: T.red)),
                  ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: T.border),
                Expanded(
                  child: chapters.isEmpty
                      ? Center(
                          child: Text('规划会列出每章的目标、冲突、转折和要回收的伏笔',
                              style: ui(11, color: T.textFaint)))
                      : ListView.builder(
                          itemCount: chapters.length,
                          itemBuilder: (_, i) {
                            final ch = chapters[i];
                            final on = writing.contains(i);
                            return Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.all(9),
                              decoration: BoxDecoration(
                                color: T.surface,
                                borderRadius:
                                    BorderRadius.circular(T.radiusSm),
                                border: Border.all(color: T.inkLine),
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                            '第 ${ch['no']} 章 · ${ch['title']}',
                                            style: ui(12,
                                                weight: FontWeight.w600)),
                                        const SizedBox(height: 3),
                                        Text('目标：${ch['goal']}',
                                            style: ui(10.5,
                                                color: T.textDim,
                                                height: 1.6)),
                                        Text('转折：${ch['turn']}',
                                            style: ui(10.5,
                                                color: T.textFaint,
                                                height: 1.6)),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  on
                                      ? Padding(
                                          padding: const EdgeInsets.only(
                                              top: 4, right: 4),
                                          child: SizedBox(
                                            width: 12,
                                            height: 12,
                                            child: CircularProgressIndicator(
                                                strokeWidth: 1.5,
                                                color: T.accent),
                                          ),
                                        )
                                      : TextButton(
                                          onPressed: busy
                                              ? null
                                              : () async {
                                                  setLocal(() =>
                                                      writing.add(i));
                                                  try {
                                                    final got = await state
                                                        .client
                                                        .continueWrite(pid,
                                                            item: ch
                                                                .cast<String,
                                                                    dynamic>(),
                                                            model: _modelRef(state));
                                                    await state
                                                        .reloadCurrentProject();
                                                    if (ctx.mounted) {
                                                      Navigator.pop(ctx);
                                                    }
                                                    state.note(
                                                        '已写入 ${got['title']} · ${got['chars']} 字');
                                                  } catch (e) {
                                                    setLocal(() =>
                                                        error = '$e');
                                                  } finally {
                                                    setLocal(() =>
                                                        writing.remove(i));
                                                  }
                                                },
                                          child: Text('写这一章',
                                              style: ui(11,
                                                  color: T.accent)),
                                        ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          ],
        );
      },
    ),
  );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.label, required this.selected, required this.onTap});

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
            style: ui(10.5,
                color: selected ? T.accent : T.textDim,
                weight: selected ? FontWeight.w600 : FontWeight.w400)),
      ),
    );
  }
}

class _NumBox extends StatefulWidget {
  const _NumBox({
    required this.value,
    required this.onChanged,
    this.min = 1,
    this.max = 9999,
  });

  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  State<_NumBox> createState() => _NumBoxState();
}

class _NumBoxState extends State<_NumBox> {
  late final TextEditingController _c =
      TextEditingController(text: '${widget.value}');

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 46,
      height: 26,
      child: TextField(
        controller: _c,
        textAlign: TextAlign.center,
        style: ui(11),
        decoration: const InputDecoration(
          isDense: true,
          contentPadding: EdgeInsets.symmetric(vertical: 6),
        ),
        onChanged: (v) {
          final n = int.tryParse(v);
          if (n != null) {
            widget.onChanged(n.clamp(widget.min, widget.max));
          }
        },
      ),
    );
  }
}

// ---------------- 故事档案（Bible） ----------------

Future<void> showBibleDialog(BuildContext context, AppState state) async {
  final pid = state.currentProject?.id;
  if (pid == null) return;

  Map<String, dynamic> status = const {};
  var busy = false;
  var stop = false;
  String? error;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) {
        if (status.isEmpty && !busy) {
          setLocal(() => busy = true);
          state.client.bibleStatus(pid).then((got) {
            if (ctx.mounted) {
              setLocal(() {
                status = got;
                busy = false;
              });
            }
          });
        }

        final total = (status['total'] as num?)?.toInt() ?? 0;
        final done = (status['done'] as num?)?.toInt() ?? 0;
        final factless = (status['factless'] as num?)?.toInt() ?? 0;
        // 摘要抽完了但事实还是 0 的章也得算「没弄完」，
        // 否则点「开始抽取」会立刻显示 100% 却什么也不做。
        final left = (total - done) + factless;

        return AlertDialog(
          backgroundColor: T.surfaceAlt,
          title: Text('故事档案', style: ui(14, weight: FontWeight.w600)),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 12),
                LinearProgressIndicator(
                  value: total == 0
                      ? 0
                      : (done + (total - factless)).clamp(0, total * 2) /
                          (total * 2),
                  minHeight: 4,
                  backgroundColor: T.border,
                  valueColor: const AlwaysStoppedAnimation(T.accent),
                ),
                const SizedBox(height: 6),
                Text('已建档 $done / $total 章 · 人物 ${status['characters'] ?? 0} · '
                    '事实 ${status['facts'] ?? 0} · 伏笔 ${status['debts'] ?? 0}'
                    '${factless > 0 ? ' · $factless 章待补事实' : ''}',
                    style: ui(10.5, color: T.textFaint)),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(error!, style: ui(10.5, color: T.red)),
                  ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text('每批 5 章，约 3–4 分钟', style: ui(9.5, color: T.textFaint)),
                    const Spacer(),
                    if (busy)
                      TextButton(
                        onPressed: () => setLocal(() => stop = true),
                        child: Text('停止', style: ui(11.5, color: T.red)),
                      )
                    else
                      TextButton(
                        onPressed: left <= 0
                            ? null
                            : () async {
                                setLocal(() {
                                  busy = true;
                                  stop = false;
                                  error = null;
                                });
                                var guard = 0;
                                while (guard < 40 && !stop) {
                                  guard++;
                                  try {
                                    final got = await state.client.buildBible(
                                        pid,
                                        limit: 5,
                                        model: _modelRef(state));
                                    if (!ctx.mounted) return;
                                    final newDone = (status['done'] as num? ?? 0) +
                                        (got['done'] as num? ?? 0);
                                    setLocal(() {
                                      status = {
                                        ...status,
                                        'done': newDone,
                                        'remaining': got['remaining'],
                                        'factless': got['factless'],
                                        'characters': got['characters'],
                                        'debts': got['debts'],
                                        'facts': got['facts'],
                                      };
                                    });
                                    // 两件事都做完才算完：摘要全建了、且没有一章零事实
                                    if ((got['remaining'] as num? ?? 0) <= 0 &&
                                        (got['factless'] as num? ?? 0) <= 0) {
                                      break;
                                    }
                                  } catch (e) {
                                    setLocal(() => error = '$e');
                                    break;
                                  }
                                }
                                if (ctx.mounted) {
                                  setLocal(() => busy = false);
                                  await state.reloadCurrentProject();
                                }
                              },
                        child: Text('开始抽取',
                            style: ui(11.5, color: T.accent, weight: FontWeight.w600)),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          ],
        );
      },
    ),
  );
}
