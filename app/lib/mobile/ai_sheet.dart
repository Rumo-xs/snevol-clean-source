import 'dart:async';

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../features/model_picker.dart';
import 'm_ui.dart';

/// 移动端的 AI 写作面板 —— 核心功能，别的地方可以缺，这个不能。
///
/// 形态用**底部弹层**而不是新页面：设计笔记第 4 条说得很清楚，
/// 「需要保留上下文时用 bottom sheet」。写作时开 AI，最需要的就是
/// 一边看正文一边让它改；跳到新页面会丢掉"我正在写这一段"这件事。
///
/// 两种活：`续写/润色` 走 writer（结果先给你看，插入需确认），
/// 其余指令走 Agent（能自己查大纲、改章节、抽事实）。
Future<void> showMobileAi(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: T.surfaceAlt,
    barrierColor: const Color(0x66000000),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.42,
      maxChildSize: 1.0,
      expand: false,
      builder: (ctx, scroll) => MobileAiPanel(
        state: state,
        scroll: scroll,
        onClose: () => Navigator.of(ctx).maybePop(),
      ),
    ),
  );
}

/// AI 面板本体。底部弹层与平板右栏用的是同一份 —— 两套实现必然会漂移。
class MobileAiPanel extends StatefulWidget {
  const MobileAiPanel({
    super.key,
    required this.state,
    this.scroll,
    this.onClose,
  });

  final AppState state;
  final ScrollController? scroll;

  /// 弹层里显示关闭键；作为常驻栏时不显示。
  final VoidCallback? onClose;

  @override
  State<MobileAiPanel> createState() => _MobileAiPanelState();
}

class _MobileAiPanelState extends State<MobileAiPanel> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _gen = false; // 这一轮是 writer（续写）还是 agent
  bool _picked = false;

  /// 这一轮是否真的收到过草稿。插入/丢弃会把 genBuffer 清空，
  /// 只看"现在为空"会把成功的那一轮误报成"模型没出正文"（真踩到过）。
  bool _gotDraft = false;

  @override
  void initState() {
    super.initState();
    _suggest();
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  AppState get s => widget.state;
  bool get _busy => s.agentRunning || s.generating;

  /// 用户进来时，正文若很长就默认给一句"接着写"，省得再想怎么开口。
  void _suggest() {
    final chapter = _chapter;
    _input.text = chapter == null ? '' : '接着这一章往下写，约 800 字。';
  }

  ChapterInfo? get _chapter {
    final p = s.currentProject;
    final id = s.currentChapterId;
    if (p == null || id == null) return null;
    for (final c in p.chapters) {
      if (c.id == id) return c;
    }
    return null;
  }

  void _send([String? text]) {
    final body = (text ?? _input.text).trim();
    if (body.isEmpty || _busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _gen = _isWriteIntent(body);
      _gotDraft = false;
    });
    if (_gen) {
      s.generate(instruction: body, task: 'write');
    } else {
      s.runAgentTask(body);
    }
    if (text != null) _input.text = body;
    _scrollToEnd();
  }

  /// 只有明确的"写正文"意图才走 writer；其余交给 Agent（它能查、能改）。
  bool _isWriteIntent(String t) {
    const keys = ['续写', '接着写', '往下写', '扩写', '润色', '改写这段'];
    return keys.any(t.startsWith) || keys.any(t.contains);
  }

  void _stop() {
    if (s.generating) s.cancelGenerate();
    if (s.agentRunning) s.cancelAgent();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(_scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) {
        final running = _busy;
        return Column(
          children: [
            if (widget.onClose != null) _grabber(),
            _header(),
            const Divider(height: 1, color: T.border),
            Expanded(
              child: ListView(
                controller: _scroll,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                children: [
                  if (!_hasContent) _intro(),
                  ..._turns(),
                  if (s.agentInstruction.isNotEmpty && s.agentRunning)
                    _bubble(s.agentInstruction, mine: true),
                  ..._steps(),
                  if (s.agentResult.trim().isNotEmpty) _answer(s.agentResult),
                  if (_gen && s.genBuffer.trim().isNotEmpty) _draft(s.genBuffer),
                  if ((s.generating ? s.reasoningBuffer : s.agentReasoning)
                      .trim()
                      .isNotEmpty)
                    _reasoning(
                        s.generating ? s.reasoningBuffer : s.agentReasoning),
                  if (_busy &&
                      s.genBuffer.trim().isEmpty &&
                      s.agentResult.trim().isEmpty &&
                      s.reasoningBuffer.trim().isEmpty &&
                      s.agentReasoning.trim().isEmpty)
                    _note('正在想… ${s.elapsedSec}s（思考型模型会先出一长串思维链）'),
                  if (s.genBuffer.trim().isNotEmpty) _markDraft(),
                  if (_gen &&
                      !s.generating &&
                      !_gotDraft &&
                      s.genBuffer.trim().isEmpty &&
                      s.genError == null)
                    _note('模型只回了思考、没出正文。预算被思维链吃光了——'
                        '换个不思考的模型，或再说一次更具体的指令。'),
                  if (s.genError != null) _error(s.genError!),
                  if (s.agentError != null) _error(s.agentError!),
                  if (s.agentStopped.isNotEmpty) _note(s.agentStopped),
                ],
              ),
            ),
            if (_gen && s.genBuffer.trim().isNotEmpty && !s.generating)
              _draftActions(),
            _composer(running),
            _stats(),
          ],
        );
      },
    );
  }

  /// build 里顺手记一下"收到过草稿"，避免插入之后误报空结果。
  Widget _markDraft() {
    _gotDraft = true;
    return const SizedBox.shrink();
  }

  Widget _grabber() => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 2),
        child: Container(
          width: 36,
          height: 4,
          decoration: BoxDecoration(
            color: T.borderStrong,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      );

  Widget _header() {
    final model = _refLabel(s.activeModel);
    final ch = _chapter;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 8),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: T.accentSoft,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text('笔', style: ui(14, weight: FontWeight.w600, color: T.accent)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('AI 写作',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(16, weight: FontWeight.w600)),
                const SizedBox(height: 1),
                Text(
                  ch == null ? '未打开章节' : '《${ch.display}》· $model',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mCaption(),
                ),
              ],
            ),
          ),
          // 模型名可能很长（DeepSeek-V4.1-Flash · x0.11），给它一个上限，
          // 否则会把标题挤成两行（真机上截到过"AI 写/作"折行）。
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 150),
            child: InkWell(
            onTap: _pickModel,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: T.inkLine),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(model,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(12.5, color: T.textDim)),
                  ),
                  const SizedBox(width: 2),
                  const Icon(Icons.expand_more, size: 14, color: T.textFaint),
                ],
              ),
            ),
          ),
          ),
          if (widget.onClose != null)
            IconButton(
              icon: const Icon(Icons.close, size: 20),
              onPressed: widget.onClose,
            ),
        ],
      ),
    );
  }

  Widget _intro() => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('说一句要什么就行', style: mSubtitle()),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _chip('接着这一章往下写，约 800 字'),
                _chip('本章体检：节奏和矛盾'),
                _chip('列出还没回收的伏笔'),
                _chip('把这段对话改得更冷一点'),
              ],
            ),
          ],
        ),
      );

  Widget _chip(String text) => InkWell(
        onTap: () => _send(text),
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: T.inkLine),
            color: T.surface,
          ),
          child: Text(text, style: ui(13.5, color: T.textDim)),
        ),
      );

  /// 历史会话（引擎落盘的那份）：只画"我说了什么 / 它答了什么"，
  /// 中间步骤留最近一轮就够，不然翻起来全是工具调用。
  List<Widget> _turns() {
    final out = <Widget>[];
    for (final t in s.agentTurns.take(6)) {
      if (t.instruction.trim().isEmpty) continue;
      out.add(_bubble(t.instruction, mine: true));
      if (t.answer.trim().isNotEmpty) out.add(_answer(t.answer));
      if (t.error.trim().isNotEmpty) out.add(_error(t.error));
    }
    return out;
  }

  bool get _hasContent =>
      s.agentTurns.isNotEmpty ||
      s.agentInstruction.isNotEmpty ||
      s.agentResult.isNotEmpty ||
      s.genBuffer.isNotEmpty;

  List<Widget> _steps() {
    final steps = s.agentSteps
        .where((e) =>
            e.type == 'tool_call' ||
            e.type == 'tool_result' ||
            e.type == 'thinking' ||
            e.type == 'error')
        .toList();
    if (steps.isEmpty) return const [];
    final shown = steps.length > 8 ? steps.sublist(steps.length - 8) : steps;
    return [
      Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: T.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: T.inkLine),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.account_tree_outlined, size: 14, color: T.textFaint),
                const SizedBox(width: 6),
                Text('执行过程 · 第 ${s.liveStep} 步',
                    style: ui(12, color: T.textFaint, weight: FontWeight.w600)),
                const Spacer(),
                if (s.agentRunning)
                  Text('${s.elapsedSec}s', style: ui(11.5, color: T.textFaint)),
              ],
            ),
            const SizedBox(height: 6),
            for (final e in shown) _stepRow(e),
          ],
        ),
      ),
    ];
  }

  Widget _stepRow(AgentEvent e) {
    final isCall = e.type == 'tool_call';
    final text = isCall
        ? '调用 ${e.name}'
        : (e.type == 'tool_result'
            ? '${e.name} · ${e.preview.isEmpty ? '完成' : e.preview}'
            : (e.type == 'error' ? '出错：${e.message}' : '思考中…'));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isCall
                ? Icons.arrow_right_alt
                : (e.type == 'error' ? Icons.error_outline : Icons.check),
            size: 13,
            color: e.type == 'error' ? T.red : T.textFaint,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ui(12, color: T.textDim, height: 1.45)),
          ),
        ],
      ),
    );
  }

  Widget _bubble(String text, {required bool mine}) => Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.only(bottom: 10, left: 40),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: mine ? T.accent : T.surface,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            text,
            style: ui(15, color: mine ? T.onAccent : T.text, height: 1.5),
          ),
        ),
      );

  Widget _answer(String text) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: T.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: T.inkLine),
        ),
        child: Text(text, style: mBody(T.text, 15)),
      );

  /// 草稿：先给你看，别直接改正文。
  Widget _draft(String text) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: T.paper,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: T.accent.withValues(alpha: 0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('草稿', style: ui(11.5, color: T.accent, weight: FontWeight.w600)),
                const SizedBox(width: 8),
                Text('${text.replaceAll(RegExp(r'\s'), '').length} 字',
                    style: ui(11.5, color: T.textFaint)),
                const Spacer(),
                if (s.generating)
                  Text('${s.elapsedSec}s', style: ui(11.5, color: T.textFaint)),
              ],
            ),
            const SizedBox(height: 8),
            Text(text, style: ui(15, height: 1.8)),
          ],
        ),
      );

  Widget _reasoning(String text) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: T.surface,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          text.length > 600 ? '…${text.substring(text.length - 600)}' : text,
          maxLines: 8,
          overflow: TextOverflow.ellipsis,
          style: ui(12, color: T.textFaint, height: 1.5),
        ),
      );

  Widget _error(String text) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: T.red.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: T.red.withValues(alpha: 0.3)),
        ),
        child: Text(text, style: ui(13.5, color: T.red, height: 1.5)),
      );

  Widget _note(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(text, style: ui(12.5, color: T.textFaint)),
      );

  Widget _draftActions() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 44,
                child: FilledButton(
                  onPressed: () {
                    s.insertGenerated(replaceAll: false);
                    _scrollToEnd();
                  },
                  style: FilledButton.styleFrom(
                    backgroundColor: T.accent,
                    foregroundColor: T.onAccent,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  child: Text('插入光标处',
                      style: ui(14, weight: FontWeight.w600, color: T.onAccent)),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 44,
              child: OutlinedButton(
                onPressed: () => s.insertGenerated(replaceAll: true),
                child: Text('替换全文', style: ui(14, color: T.textDim)),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: '丢弃草稿',
              onPressed: s.discardGenerated,
              icon: const Icon(Icons.delete_outline, size: 20, color: T.textFaint),
            ),
          ],
        ),
      );

  Widget _composer(bool running) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      decoration: const BoxDecoration(
        color: T.surfaceAlt,
        border: Border(top: BorderSide(color: T.border)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 132),
                child: TextField(
                  controller: _input,
                  minLines: 1,
                  maxLines: 4,
                  style: ui(15),
                  textInputAction: TextInputAction.newline,
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: T.surface,
                    hintText: '请尽情吩咐',
                    hintStyle: ui(14.5, color: T.textFaint),
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(color: T.inkLine),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(color: T.inkLine),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: const BorderSide(color: T.accent),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 48,
              height: 48,
              child: Material(
                color: running ? T.surfaceHover : T.accent,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: running ? _stop : () => _send(),
                  child: Icon(
                    running ? Icons.stop : Icons.arrow_upward,
                    size: 22,
                    color: running ? T.textDim : T.onAccent,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _stats() {
    final u = s.lastUsage;
    final parts = <String>[];
    if (u != null) {
      parts.add('输入 ${u.input}');
      parts.add('输出 ${u.output}');
    }
    if (s.agentRunning || s.agentResult.isNotEmpty) {
      parts.add('${s.liveStep} 步');
      if (s.elapsedSec > 0) parts.add('${s.elapsedSec}s');
    }
    if (parts.isEmpty) {
      parts.add(s.activeModel ?? '未选模型');
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(parts.join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(11.5, color: T.textFaint)),
          ),
          if (s.agentRunning || s.generating)
            Text('运行中', style: ui(11.5, color: T.accent)),
        ],
      ),
    );
  }

  String _refLabel(String? ref) {
    if (ref == null) return '选模型';
    for (final p in s.providers) {
      for (final m in p.models) {
        if ('${p.id}/${m.id}' == ref) return m.label;
      }
    }
    return ref;
  }

  Future<void> _pickModel() async {
    if (_picked) return;
    _picked = true;
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: T.surfaceAlt,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: SizedBox(
          height: 460,
          child: ModelMenu(
            state: s,
            selected: s.activeModel,
            maxHeight: 460,
            onPick: (ref, _) => Navigator.pop(sheetCtx, ref),
          ),
        ),
      ),
    );
    _picked = false;
    if (picked != null && picked.isNotEmpty) s.selectModel(picked);
  }
}
