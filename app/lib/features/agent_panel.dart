import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../core/app_state.dart';
import '../core/motion.dart';
import '../core/cost_format.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';
import '../core/xml_message.dart';
import '../widgets/md_text.dart';
import 'agent_inspector.dart';
import 'model_picker.dart';
import 'resource_dialogs.dart';
import '../core/ink_icons.dart';
import '../core/ink_ui.dart';
import 'agent_tasks_dialog.dart';

/// Agent 面板：对话式。
///
/// 之前是「模型下拉 + 单次/多 Agent 两档 + 指令框 + 执行按钮 + 输出区」的功能堆叠，
/// 两个模式实际上做的是同一件事，用户得先选档再说话。现在只剩一个输入框：
/// 你说一句，它把每一步摊在对话里，结果接在最后。
class AgentPanel extends StatefulWidget {
  const AgentPanel({super.key, required this.state});

  final AppState state;

  @override
  State<AgentPanel> createState() => _AgentPanelState();
}

class _AgentPanelState extends State<AgentPanel> {
  final _instruction = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  bool _initialJump = false;

  /// 上一次渲染时的轮次数量 / 项目。用来判断"内容变了，该重新定位到底部"。
  int _lastTurnCount = -1;
  String? _lastProjectId;

  /// 是否"跟着最新输出走"。
  ///
  /// 不能用 `_atBottom` 判断：流式输出时内容一涨，原本在底部也会立刻变成
  /// "不在底部"，跟随就断了。这里只看**用户自己**往上翻的动作 ——
  /// 他翻上去就停止跟随，自己滚回底部再恢复。
  bool _stick = true;
  bool _atBottom = true;

  /// 授权卡是否正在显示。防止 rebuild 时重复弹。
  bool _permOpen = false;

  /// 长会话只渲染最近 [_keepRecent] 轮，更早的折叠。
  /// 106 步的任务若全量构建，每个流式节拍都要重建一百多张卡片 ——
  /// 这就是"任务跑久了卡顿"的第一源头。
  bool _showAll = false;
  static const int _keepRecent = 30;

  int _visibleFrom(int total) =>
      _showAll || total <= _keepRecent ? 0 : total - _keepRecent;

  AppState get s => widget.state;

  /// Agent 提交了全局写入请求 —— 弹卡让用户确认。
  ///
  /// Agent 那边只有一个 prepare 出来的票，拿不到 commit，所以点「拒绝」
  /// 之后那张票就是废的，不会有人偷偷把它用掉。
  Future<void> _showPermission(Map<String, dynamic> perm) async {
    final ticket = '${perm['ticket']}';
    final preview = (perm['preview'] as Map?) ?? const {};
    final op = '${preview['op'] ?? 'create'}';
    final opText = switch (op) {
      'create' => '新建',
      'update' => '修改',
      'delete' => '删除',
      _ => op,
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Agent 想写全局知识库'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _kvLine('操作', opText),
            _kvLine('标题', '${preview['title']}'),
            if (op != 'delete') _kvLine('字数', '${preview['chars']} 字'),
            const SizedBox(height: 10),
            Text(
                '全局库所有项目共用。确认后这一条会立刻对其它书可见，'
                '授权 5 分钟内有效且只能用一次。',
                style: ui(10.5, color: T.textFaint, height: 1.6)),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('拒绝')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('允许并写入')),
        ],
      ),
    );

    s.pendingPermission = null;
    _permOpen = false;
    if (ok != true) {
      if (mounted) setState(() {});
      return;
    }
    try {
      await s.client.commitGlobalWrite(ticket);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已写入全局知识库')));
      setState(() {});
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('写入失败：$e')));
      setState(() {});
    }
  }

  Widget _kvLine(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(
                width: 48, child: Text(k, style: ui(10.5, color: T.textFaint))),
            Expanded(child: Text(v, style: ui(11))),
          ],
        ),
      );

  @override
  void initState() {
    super.initState();
    // 这行以前漏了：_onScroll 从来没被挂上，
    // 于是"用户是否在底部"永远停在初始值，追底逻辑等于没有判断依据。
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _focus.dispose();
    _instruction.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// 用户往上翻时不再追底，并给一个「回到底部」的按钮。
  void _onScroll() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final atBottom = pos.pixels >= pos.maxScrollExtent - 32;
    // 只有"用户手指/滚轮往上拖"才关掉跟随；内容自然增高不算
    if (pos.userScrollDirection == ScrollDirection.forward) _stick = false;
    if (atBottom) _stick = true;
    if (atBottom != _atBottom && mounted) setState(() => _atBottom = atBottom);
  }

  void _follow() {
    if (!_scroll.hasClients) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      // 内容刚插进来时第一帧的高度还没排完（markdown 分块、表格都算得慢），
      // 补一帧再跳一次，否则会停在"差一点点"的位置，看着像没跳到底。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    });
  }

  bool get _busy => s.agentRunning || s.pipelineRunning;

  /// 会话结论里的软链接：知识库开弹窗并选中那一篇，正文跳章并定位。
  void _followSoftLink(String target) {
    final t = target.trim();
    if (t.startsWith('ch')) {
      s.openSoftLink(t);
      return;
    }
    if (t.startsWith('k')) {
      // `k004#黑账本` 的 # 后面是提示词，定位交给详情页自己按 id 找
      showKnowledgeDialog(context, s, docId: t.split('#').first.trim());
    }
  }

  void _send() {
    final text = _instruction.text.trim();
    if (text.isEmpty || _busy) return;
    _instruction.clear();
    s.runAgentTask(text);
    _follow();
  }

  void _stop() {
    if (s.agentRunning) {
      s.cancelAgent();
    } else if (s.pipelineRunning) {
      s.cancelPipeline();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Agent 提交了全局写入请求就弹卡。放 build 里而不是事件回调里，
    // 是因为事件流那一层没有 context，弹不了 dialog。
    final pending = s.pendingPermission;
    if (pending != null && !_permOpen) {
      _permOpen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showPermission(pending);
      });
    }
    return Container(
      decoration: const BoxDecoration(
        gradient: T.panelGradient,
        border: Border(
          // 左侧一道朱砂细线：对话区和正文区要有明确的分界
          left: BorderSide(color: T.accent, width: 2),
          top: BorderSide(color: T.hairline),
        ),
      ),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.enter, control: true): _send,
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(),
            const Divider(height: 1, color: T.border),
            _autoBar(),
            Expanded(child: _transcript()),
            _composer(),
            AgentGauge(state: s),
          ],
        ),
      ),
    );
  }

  // ---- 自动写作进度条 ----
  //
  // 只在有任务时占位。它**不参与 `_busy`** —— 任务跑在引擎的 JobQueue 里，
  // 不占 Agent 那条 SSE，所以进度条亮着的时候你照样能对话、能改别的章。

  Widget _autoBar() {
    final t = s.autoTask;
    if (t == null) return const SizedBox.shrink();
    final nodes = ((t['nodes'] as List?) ?? const []).cast<Map>();
    final total = nodes.length;
    final done = nodes.where((n) => '${n['phase']}' == 'done').length;
    final failed = nodes.where((n) => '${n['phase']}' == 'failed').length;
    final running = nodes.where((n) => '${n['phase']}' == 'running').toList();
    final head = running.isEmpty ? '' : '${running.first['title']}';

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 10, 9),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: T.inkLineFaint)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const BrushIcon(Icons.auto_awesome, size: 12, color: T.accent),
              const SizedBox(width: 6),
              Text('自动写作', style: ui(11.5, color: T.text)),
              const SizedBox(width: 8),
              Text('$done/$total', style: ui(10.5, color: T.accent)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  head.isEmpty ? (s.autoNote.isEmpty ? '已排好队' : s.autoNote) : head,
                  style: ui(10.5, color: T.textDim),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (!s.autoRunning && failed > 0) _autoAction('续跑', s.resumeAutoWrite),
              _autoAction('收起', s.dismissAutoTask),
            ],
          ),
          const SizedBox(height: 7),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: total == 0 ? 0 : done / total,
              minHeight: 3,
              backgroundColor: T.surfaceHover,
              valueColor: AlwaysStoppedAnimation<Color>(T.accent),
            ),
          ),
        ],
      ),
    );
  }

  Widget _autoAction(String label, VoidCallback onTap) => Padding(
        padding: const EdgeInsets.only(left: 10),
        child: GestureDetector(
          onTap: onTap,
          child: Text(label, style: ui(10.5, color: T.textDim)),
        ),
      );

  void _startAuto(int chapters) {
    final text = _instruction.text.trim();
    if (s.currentProject == null) return;
    if (text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('先在输入框里写一句：要它写什么')),
      );
      return;
    }
    s.startAutoWrite(text, chapters: chapters);
    _instruction.clear();
  }

  // ---- 顶栏 ----

  Widget _header() {
    return Container(
      height: 42,
      padding: const EdgeInsets.fromLTRB(14, 0, 6, 0),
      child: Row(
        children: [
          const BrushIcon(Icons.auto_awesome_outlined, size: 15, color: T.accent),
          const SizedBox(width: 7),
          Text('Agent', style: ui(13, weight: FontWeight.w600)),
          const SizedBox(width: 8),
          if (_busy) ...[
            const SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(strokeWidth: 1.5, color: T.accent),
            ),
            const SizedBox(width: 6),
            Text('${s.elapsedSec}s', style: ui(10.5, color: T.accent)),
          ],
          const Spacer(),
          IconButton(
            onPressed: () => AgentTasksDialog.show(context, s),
            tooltip: '任务分派：写作器 / 剧情生成器 / 参谋在干什么',
            iconSize: 16,
            color: s.allSubRuns.any((r) => !r.done) ? T.accent : T.textFaint,
            hoverColor: T.surfaceHover,
            splashRadius: 15,
            icon: const BrushIcon(Icons.account_tree_outlined),
          ),
          IconButton(
            onPressed: () => AgentInspectorDialog.show(context, s),
            tooltip: '审阅 / 上下文 / 日志 / 轨迹',
            iconSize: 16,
            color: T.textFaint,
            hoverColor: T.surfaceHover,
            splashRadius: 15,
            icon: const BrushIcon(Icons.tune),
          ),
        ],
      ),
    );
  }

  // ---- 对话区 ----

  Widget _transcript() {
    final turns = s.agentTurns;
    // 必须有 agentInstruction：刚按发送、第一个工具还没回来时，
    // steps/result/error 全是空的 —— 少了这一条，用户的气泡会凭空消失，
    // 等整个任务跑完才一起弹出来（这就是「步骤全不可见」的根源）。
    // `s.agentRunning` 必须算进来：只要任务还在跑，就绝不能显示"说一句要做什么就行"
    // 这张欢迎页 —— 那会让人以为任务没了（真实发生过：切页面回来一片空白）。
    // 即使 live 明细因为某种原因被清空，也至少留出"进行中"的位置。
    final hasLive = s.agentRunning ||
        s.agentInstruction.isNotEmpty ||
        s.agentSteps.isNotEmpty ||
        s.agentResult.isNotEmpty ||
        s.agentError != null ||
        s.agentStopped.isNotEmpty;
    final hasPipeline =
        s.pipelineEvents.isNotEmpty || s.pipelineRunning || s.pipelineError != null;

    if (turns.isEmpty && !hasLive && !hasPipeline) return _empty();

    // 只有用户没往上翻时才追底。
    // 之前是 `if (s.agentRunning) _follow();` —— 无条件，每帧重建都把人拽回底部，
    // 长任务输出时根本没法往上翻历史。
    //
    // 换项目要重新定位：轮次数量可能刚好一样，只比数量会漏。
    final pid = s.currentProject?.id;
    if (pid != _lastProjectId) {
      _lastProjectId = pid;
      _initialJump = false;
      _lastTurnCount = -1;
      _stick = true;
    }

    if (s.agentRunning) {
      if (_stick) _follow();
    } else if (!_initialJump || turns.length != _lastTurnCount) {
      // 首次打开时 `turns` 往往还是空的（异步加载），那一刻跳到底等于跳到
      // 一个空列表的底（0）；数据到了反而停在顶部。所以轮次数量变化也要重跳。
      _initialJump = true;
      _lastTurnCount = turns.length;
      _follow();
    }

    return Stack(
      children: [
        Scrollbar(
          controller: _scroll,
          // **不用 ListView**：它只构建可见区，远处的轮次没有 widget，
          // `GlobalKey.currentContext` 就是 null —— 索引点了也不会跳。
          // 换成整列构建（会话一般几十轮，这个量级撑得住）。
          child: SingleChildScrollView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_visibleFrom(turns.length) > 0)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Center(
                      child: PanelButton(
                        label: '展开更早的 $_visibleFrom 轮',
                        icon: Icons.expand_less,
                        plainIcon: true,
                        emphasis: PanelEmphasis.ghost,
                        onTap: () => setState(() => _showAll = true),
                      ),
                    ),
                  ),
                for (var i = _visibleFrom(turns.length); i < turns.length; i++)
                  KeyedSubtree(
                    key: _turnKey(i),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _turnBlock(turns[i]),
                    ),
                  ),
                if (hasLive) ..._liveBlock(),
              ],
            ),
          ),
        ),
        // 会话索引：以「用户消息」为锚点，长会话里直接跳到某一轮
        if (turns.length >= 4)
          Positioned(
            right: 0,
            top: 10,
            bottom: 54,
            child: _TurnIndex(turns: turns, onJump: _jumpTo),
          ),
        if (!_atBottom || !_stick)
          Positioned(
            right: 14,
            bottom: 12,
            child: _JumpToBottom(onTap: () {
              setState(() => _stick = true);
              _follow();
            }),
          ),
      ],
    );
  }

  List<Widget> _liveBlock() {
    final rows = _liveStepRows();
    return [
      // 新一轮进来时整块淡入，而不是"啪"地出现在屏幕上
      FadeSlideIn(
        offset: 6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _liveBlockInner(rows),
        ),
      ),
    ];
  }

  List<Widget> _liveBlockInner(List<Widget> rows) {
    return [
      if (s.agentInstruction.isNotEmpty) _bubble(s.agentInstruction),
      if (s.agentInstruction.isNotEmpty) const SizedBox(height: 8),
      if (rows.isNotEmpty)
        _ProcessBlock(
          rows: rows,
          count: s.agentSteps.length,
          initiallyOpen: true,
        ),
      // **主代理的产出在上，子代理详情在下。**
      // 以前子代理观察台排在回答前面，一展开就是把主代理的正文顶到屏幕外，
      // 读起来像"子代理抢了主代理的位置"。它本质是过程细节，属于末尾。
      if (s.subFailures > 0) _subFailBanner(s.subFailures),
      if (s.agentError != null) _errorBox(s.agentError!),
      // 思维链：只在跑的时候显示末尾几行，跑完就不留了（它不是结论）
      if (s.agentRunning && s.agentReasoning.isNotEmpty)
        _reasoningTail(s.agentReasoning),
      if (s.agentResult.isNotEmpty)
        _answer(s.agentResult, collapse: false, live: s.agentRunning),
      if (s.agentStopped.isNotEmpty) _stopNote(s.agentStopped),
      if (s.subRuns.isNotEmpty)
        _SubAgentConsole(runs: s.subRuns, running: s.agentRunning),
      const SizedBox(height: 16),
    ];
  }

  List<Widget> _liveStepRows() {
    final rows = <Widget>[];
    for (final ev in s.agentSteps) {
      final row = _stepRow(ev);
      if (row != null) rows.add(row);
    }
    if (s.agentRunning) rows.add(_runningRow());
    return rows;
  }

  /// 一轮已经落盘的历史对话：气泡 + 可折叠的执行过程 + 结论。
  /// 每一轮一个 key，索引点击时用它定位。
  ///
  /// **必须按下标存，不能按 turn.id**：迁移过来的老会话 id 是空的，
  /// 退化成 ts 时两轮可能撞成同一个 GlobalKey —— 同一个 key 挂在两个 widget 上，
  /// Flutter 会直接抛 `_dependents.isEmpty is not true` 红屏（真的炸过）。
  final Map<int, GlobalKey> _turnKeys = {};

  GlobalKey _turnKey(int index) =>
      _turnKeys.putIfAbsent(index, () => GlobalKey());

  void _jumpTo(int index) {
    final ctx = _turnKeys[index]?.currentContext;
    if (ctx == null) {
      // 目标还在折叠区：展开后下一帧再跳
      if (!_showAll) {
        setState(() => _showAll = true);
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpTo(index));
      }
      return;
    }
    if (!_scroll.hasClients) return;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;

    // 用户主动跳转时先松开"追底"，否则下一帧又被拉回最下面
    setState(() => _stick = false);

    // 用 getOffsetToReveal 算出目标偏移，再 animateTo —— 比 ensureVisible 可靠：
    // 后者在嵌套滚动 / 全局 key 场景下常静默失败，看起来就是"没有过渡直接跳"。
    final pos = _scroll.position;
    final viewport = RenderAbstractViewport.of(box);
    final target = viewport
        .getOffsetToReveal(box, 0.04)
        .offset
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOutCubic,
    );
  }

  List<Widget> _turnBlock(ChatTurn t) {
    final stepRows = <Widget>[];
    for (final st in t.steps) {
      final row = _chatStepRow(st);
      if (row != null) stepRows.add(row);
    }
    final at = t.ts > 0
        ? DateTime.fromMillisecondsSinceEpoch((t.ts * 1000).round())
        : null;
    final children = <Widget>[
      if (t.instruction.isNotEmpty) _bubble(t.instruction, at: at),
      if (t.instruction.isNotEmpty) const SizedBox(height: 8),
      if (stepRows.isNotEmpty)
        _ProcessBlock(
          rows: stepRows,
          count: t.stepCount > 0 ? t.stepCount : t.steps.length,
          initiallyOpen: false),
      if (_countStepFails(t.steps) > 0) _subFailBanner(_countStepFails(t.steps)),
      if (t.error.isNotEmpty) _errorBox(t.error),
      if (t.answer.isNotEmpty) _answer(t.answer),
      if (t.stop.isNotEmpty) _stopNote(t.stop),
      const SizedBox(height: 18),
    ];
    return [
      FadeSlideIn(
        child: _TurnCard(
          onDelete: () => _confirmDeleteTurn(t),
          onRetry: () => _fillInstruction(t.instruction),
          cost: agentCostLine(t),
          children: children,
        ),
      ),
    ];
  }

  /// 把这一轮的指令填回输入框（不自动发送），改一改再跑。
  void _fillInstruction(String text) {
    _instruction.text = text;
    _instruction.selection = TextSelection.collapsed(offset: text.length);
    setState(() {});
    _focus.requestFocus();
  }

  Future<void> _confirmDeleteTurn(ChatTurn t) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('删除这一轮？', style: ui(14, weight: FontWeight.w600)),
        content: Text(
          '只删这一轮的对话记录（含步骤），正文和设定不受影响。\n'
          '删除后模型也看不到这段上下文了。',
          style: ui(11.5, color: T.textDim, height: 1.7),
        ),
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
      await s.deleteAgentTurn(t.id);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除失败：$e', style: ui(12))),
      );
    }
  }

  Widget? _chatStepRow(ChatStep st) {
    switch (st.type) {
      case 'tool_call':
        final write = _isWriteTool(st.name);
        return _activity(_toolIcon(st.name, write), _toolLabel(st.name), st.detail,
            color: write ? T.accent : T.textDim);
      case 'tool_result':
        return _toolResult(st.name, st.chars, st.detail);
      case 'artifact':
        return _artifactChip(st.name, st.detail, st.label);
      case 'blocked':
        return _activity(Icons.block, '已拦截', st.detail, color: T.red);
      case 'route':
        return _activity(Icons.alt_route, '路由', st.detail, color: T.textFaint);
      case 'parallel_start':
        return _activity(Icons.bolt, st.label, st.detail, color: T.accent);
      case 'delegate_start':
        return _activity(Icons.account_tree_outlined, st.label, st.detail,
            color: T.accent);
      case 'delegate_done':
        return _subResult(st.label, st.body, meta: st.detail, bad: !st.ok);
      default:
        return null;
    }
  }

  /// 写操作的产物：一个能点过去的软链接。
  ///
  /// 以前写完只在正文里说一句「已新建资料 k016」，用户还得自己去知识库找。
  /// 这里直接把产物变成一颗可点的 chip —— 和模型自己写的 `[[k016]]` 同一条路。
  Widget _artifactChip(String kind, String id, String label) {
    final isChapter = kind == 'chapter';
    final text = '${label.isEmpty ? (isChapter ? '正文' : '资料') : label} $id';
    // **宽度取自父级实测值**：父级多宽，芯片最多就多宽。
    // 只靠 Flexible 不够 —— Row(min) 会先按自然宽度量一遍，父级一旦
    // 拿不到确切宽度（比如在外层 Row / 折叠面板里），它就按最长那行撑出去。
    return LayoutBuilder(builder: (ctx, box) {
      final maxW = box.maxWidth.isFinite ? box.maxWidth : 260.0;
      return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxW),
          child: InkWell(
          onTap: id.isEmpty ? null : () => _followSoftLink(id),
          borderRadius: BorderRadius.circular(5),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: T.accentSoft,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: T.accent.withValues(alpha: 0.35)),
            ),
            // **必须给 Text 留收缩空间**：以前是 Row(min) + 裸 Text，
            // 标题一长就按自然宽度撑出去，父级窄一点就报
            // 「OVERFLOWED BY 1 PIXELS」（2026-11-18 实测）。
            // Flexible + ellipsis 让芯片永远不超过可用宽度。
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                BrushIcon(
                    isChapter ? Icons.article_outlined : Icons.library_books_outlined,
                    size: 12,
                    color: T.accent),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    text,
                    style: ui(11, color: T.accent),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
        ),
      ),
      );
    });
  }

  /// 工具结果一行说清，不要把正文/设定原文倒进会话。
  Widget _toolResult(String name, int chars, String preview) {
    final n = chars > 0 ? chars : preview.length;
    switch (name) {
      case 'read_chapter':
        return _activity(Icons.auto_stories_outlined, '正文已读入',
            '${fmtNum(n)} 字', color: T.textFaint, openText: preview);
      case 'write_chapter':
        return _activity(Icons.check_rounded, '已写入正文',
            '${fmtNum(n)} 字', color: T.green, openText: preview);
      case 'search_text':
        return _activity(Icons.search, '检索完成',
            '${fmtNum(n)} 字命中', color: T.textFaint, openText: preview);
      case 'get_setting':
        return _activity(Icons.tune, '设定已读入',
            '${fmtNum(n)} 字', color: T.textFaint, openText: preview);
      case 'delegate':
        return _activity(Icons.account_tree_outlined, '子代理返回',
            '${fmtNum(n)} 字', color: T.textFaint, openText: preview);
      default:
        if (preview.length > 120) {
          return _activity(Icons.output_rounded, '返回结果',
              '${fmtNum(n)} 字', color: T.textFaint, openText: preview);
        }
        return _result(preview);
    }
  }

  /// 子代理返回的一行。
  ///
  /// 短结果**必须直接摊开**：以前这里只写「返回 9 字」，那 9 个字是什么
  /// 得点两层才看得到 —— 而 9 个字恰恰是最该被看见的那种返回
  /// （「没有找到」「调用失败」「未给出结论」）。长结果才折进展开里。
  Widget _subResult(String label, String text, {String meta = '', bool bad = false}) {
    final color = bad ? T.red : T.textFaint;
    final body = stripToolMarkup(text).trim();
    final head = [label, if (meta.isNotEmpty) meta].join('  ');

    if (body.isNotEmpty && body.length <= 240) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: BrushIcon(Icons.account_tree_outlined, size: 13, color: color),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(head,
                      style: ui(11, color: color, weight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  SelectableText(body,
                      style: ui(10.5, color: T.textDim, height: 1.7)),
                ],
              ),
            ),
          ],
        ),
      );
    }
    return _activity(Icons.account_tree_outlined, label,
        meta.isEmpty ? '${fmtNum(body.length)} 字' : meta,
        color: color, openText: body);
  }

  String _dur(int ms) {
    if (ms <= 0) return '';
    final s = ms / 1000;
    if (s < 60) return '${s.toStringAsFixed(1)}s';
    final m = s ~/ 60;
    return '${m}m${(s - m * 60).round()}s';
  }

  int _countStepFails(List<ChatStep> steps) =>
      steps.where((e) => e.type == 'delegate_done' && !e.ok).length;

  /// 子代理没正常返回时横一条红字。
  ///
  /// 主代理通常会把「没查到」嚼进自己的叙述里，一句不提 ——
  /// 它继续往下推，界面上一片安静，用户以为资料都齐了。
  Widget _subFailBanner(int n) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        color: T.red.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: T.red.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: BrushIcon(Icons.warning_amber_rounded, size: 13, color: T.red),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '$n 个子代理没有正常返回 —— 展开「执行过程」看它的原话',
              style: ui(10.5, color: T.red, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _errorBox(String text) {
    return Container(
      margin: const EdgeInsets.only(top: 4, bottom: 8),
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: T.red.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: T.red.withValues(alpha: 0.35)),
      ),
      child: Text(text, style: ui(11, color: T.red, height: 1.6)),
    );
  }

  /// 这一轮是「停下」而不是「答完」时，给一行小字说明原因。
  Widget _stopNote(String reason) {
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 4, left: 2),
      child: Text('本轮因「$reason」结束',
          style: ui(9.5, color: T.textFaint, height: 1.5)),
    );
  }

  /// 思维链末端：极淡的一小段，让人知道它在想，但别抢结论的位置。
  /// 思维链：装进一个**有边框、有高度上限、能自己滚**的小容器里。
  /// 之前是裸的三行淡字，任务跑起来之后既看不出它在动，也没法往回翻。
  Widget _reasoningTail(String text) {
    final tail = text.length > 4000 ? text.substring(text.length - 4000) : text;
    return Container(
      margin: const EdgeInsets.only(bottom: 8, left: 2, right: 2),
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      constraints: const BoxConstraints(maxHeight: 150),
      decoration: BoxDecoration(
        color: T.surfaceAlt.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: T.border),
      ),
      child: SingleChildScrollView(
        reverse: true,           // 始终贴住最新一行，像终端
        child: Text(
          tail,
          style: ui(10.5, color: T.textDim.withValues(alpha: 0.9), height: 1.75),
        ),
      ),
    );
  }

  Widget _answer(String text, {bool collapse = true, bool live = false}) {
    // 和用户气泡同一套尺寸/圆角，只是左右镜像 —— 两边不对称看起来像两个人
    // 在说两种语言
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 4),
      child: Align(
        alignment: Alignment.centerLeft,
        // **跟着面板走，但留行长上限**。
        // 以前写死 maxWidth:300 —— 面板拉宽了气泡还卡在 300（右边一大片空），
        // 面板收窄时又顶出去。现在撑满可用宽，560 封顶防止一行排到 60 字。
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Container(
          width: double.infinity,
          margin: const EdgeInsets.only(right: 10),
          padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
          decoration: BoxDecoration(
            color: T.surface,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(10),
              topRight: Radius.circular(10),
              bottomLeft: Radius.circular(3),
              bottomRight: Radius.circular(10),
            ),
            border: Border.all(color: T.inkLine),
          ),
          child: _AnswerText(text,
              collapse: collapse, onLink: _followSoftLink, live: live),
        ),
        ),
      ),
    );
  }

  Widget _empty() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BrushIcon(
              s.currentProject == null
                  ? Icons.menu_book_outlined
                  : Icons.auto_fix_high_outlined,
              size: 26,
              color: T.textFaint,
            ),
            const SizedBox(height: 12),
            Text(
              s.currentProject == null
                  ? '先在「书库」打开一本长篇'
                  : '说一句要做什么就行。\n它会自己查设定、读章节、改文件。',
              textAlign: TextAlign.center,
              style: ui(11.5, color: T.textFaint, height: 1.9),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bubble(String text, {DateTime? at}) {
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Container(
        // 同上：随面板宽度自适应，只在左侧留一点，别和边缘贴死
        width: double.infinity,
        margin: const EdgeInsets.only(left: 10),
        padding: const EdgeInsets.fromLTRB(11, 8, 11, 7),
        decoration: BoxDecoration(
          color: T.surfaceHover,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(10),
            topRight: Radius.circular(10),
            bottomLeft: Radius.circular(10),
            bottomRight: Radius.circular(3),
          ),
          border: Border.all(color: T.inkLine),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            SelectableText(text, style: ui(12.5, height: 1.65)),
            if (at != null)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(
                  '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}',
                  style: ui(8.5, color: T.textFaint),
                ),
              ),
          ],
        ),
        ),
      ),
    );
  }

  Widget? _stepRow(AgentEvent ev) {
    switch (ev.type) {
      case 'thinking':
        // 步号没有信息量，对话里不留噪音
        return null;
      case 'artifact':
        return _artifactChip(ev.name, ev.content, ev.task);
      case 'route':
        return _activity(Icons.alt_route, '路由', ev.hint, color: T.textFaint);
      case 'parallel_start':
        return _activity(Icons.bolt, '并行委派 ${ev.count} 个', ev.agents.join(' · '),
            color: T.accent);
      case 'delegate_start':
        // **这里只留一行索引**。任务全文、实时流、最终结果全在下面那个
        // 「子代理输出」控制台里；时间线再把 task 摊一遍，就是同一段话
        // 在屏幕上出现两次 —— 用户反馈的"杂乱"就是这么来的。
        final key = ev.call.isEmpty ? ev.agent : ev.call;
        final sub = s.subStreams[key] ?? '';
        return _activity(
          Icons.account_tree_outlined,
          '委派给 ${ev.name}',
          sub.isEmpty ? '' : '输出中 ${fmtNum(sub.length)} 字',
          color: T.accent,
        );
      case 'delegate_done':
        final bad = AppState.subStopIsError(ev.stop);
        final meta = <String>[
          '${fmtNum(ev.chars)} 字',
          if (ev.steps > 0) '${ev.steps} 步',
          if (ev.elapsedMs > 0) _dur(ev.elapsedMs),
          if (ev.stop.isNotEmpty) ev.stop,
        ].join(' · ');
        return _subResult('${ev.name} 返回', ev.preview, meta: meta, bad: bad);
      case 'sub_note':
        // 子代理/润色的进度（「第 2/4 段」「已润色 337→273 字」）。
        // 不渲染的话这些事件等于白发 —— 用户在润色那十几秒里只看到一片静止。
        return _activity(Icons.more_horiz, '进度', ev.content, color: T.textFaint);
      case 'blocked':
        return _activity(Icons.block, '已拦截', '${ev.name} 需要显式授权', color: T.red);
      // 引擎判出「这一轮输出不完整」（撞上限 / 断流 / 内容门软切）。
      // 不说话的话，用户看到的仍然是「跑到一半莫名其妙短了一截」——
      // 那正是这条提示要消灭的观感。详见 docs/RUNTIME_DIAG.md。
      case 'warning':
        return _activity(Icons.content_cut, '输出不完整', ev.message,
            color: T.red);
      // 上游把正文换成了固定拒答 —— 不是模型拒绝，换模型就能过。
      // 不显示的话，用户只看到「一句话 + 停了」，会以为是账号问题去改配置。
      case 'gate_retry':
        return _activity(Icons.swap_horiz, '通道拦截，已换模型重试', ev.message,
            color: T.red);
      case 'tool_call':
        return _toolRow(ev);
      case 'tool_result':
        return _toolResult(ev.name, ev.chars, ev.preview);
      default:
        return null;
    }
  }

  Widget _toolRow(AgentEvent ev) {
    final isWrite = _isWriteTool(ev.name);
    // 计划不该把原始 JSON 摊在时间线上：`2/3 完成 · 当前：补完最后两段`
    // 才是人（和作者）看得懂的那一行。
    final arg = ev.name == 'update_plan'
        ? _planSummary(ev.args)
        : ev.args.entries
            .where((e) => e.key != 'content')
            .map((e) => '${e.key}=${_short(e.value)}')
            .join(' · ');
    return _activity(
      _toolIcon(ev.name, isWrite),
      _toolLabel(ev.name),
      arg,
      color: isWrite ? T.accent : T.textDim,
    );
  }

  String _planSummary(Map<String, dynamic> args) {
    final raw = args['steps'];
    if (raw is! List) return '';
    var done = 0;
    var cur = '';
    for (final e in raw) {
      if (e is! Map) continue;
      final st = '${e['status'] ?? ''}';
      if (st == 'done' || st == 'dropped') done++;
      if (st == 'doing') cur = '${e['text'] ?? ''}';
    }
    if (cur.isEmpty) cur = '${(raw.first is Map) ? (raw.first as Map)['text'] ?? '' : ''}';
    return '$done/${raw.length} 完成${cur.isEmpty ? '' : ' · 当前：$cur'}';
  }

  bool _isWriteTool(String name) =>
      // `update_plan` 不是写操作：它只写模型自己的进度表，不该染成橙色。
      name != 'update_plan' &&
      (name.startsWith('write') ||
      name.startsWith('update') ||
      name.startsWith('create') ||
      name == 'add_debt' ||
      name == 'resolve_debt');

  IconData _toolIcon(String name, bool write) {
    if (name == 'update_plan') return Icons.checklist;
    return write ? Icons.edit_note : Icons.search;
  }

  String _toolLabel(String name) {
    const zh = {
      'get_setting': '读取设定',
      'list_outline': '列出章节',
      'read_chapter': '读取章节',
      'search_text': '全文搜索',
      'write_chapter': '写入正文',
      'create_chapter': '新建章节',
      'update_character': '更新角色',
      'update_volume': '更新卷',
      'update_project': '更新全书设定',
      'add_debt': '记一笔伏笔',
      'resolve_debt': '回收伏笔',
      'set_chapter_plan': '章节计划',
      'refresh_summary': '重算摘要',
      'search_knowledge': '查知识库',
      'read_knowledge': '读资料',
      'list_knowledge': '列资料',
      'list_skills': '列技能包',
      'load_skill': '加载技能',
      'read_skill_file': '读技能附件',
      'delegate': '委派',
      'update_plan': '更新计划',
      'digest_chapters': '批量摘要',
      'read_chapters': '批量读章',
    };
    return zh[name] ?? name;
  }

  /// 一行活动：图标 + 粗体动作 + 灰掉的细节。就是参考图里那种步骤行。
  Widget _activity(IconData icon, String label, String detail,
      {Color color = T.textDim, String? openText}) {
    final body = openText ?? detail;
    return _ActivityRow(
      icon: icon,
      label: label,
      detail: detail,
      body: body,
      color: color,
    );
  }

  Widget _result(String raw) {
    final text = stripToolMarkup(raw);
    return Padding(
      padding: const EdgeInsets.only(left: 20, bottom: 9),
      child: Text(
        text,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: ui(10.5, color: T.textFaint, height: 1.55),
      ),
    );
  }

  Widget _runningRow() {
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 4),
      child: Row(
        children: [
          const SizedBox(
            width: 11,
            height: 11,
            child: CircularProgressIndicator(strokeWidth: 1.5, color: T.accent),
          ),
          const SizedBox(width: 8),
          // 这行在 300dp 面板里会被长步数/缓存数顶出右边界（黄黑斜纹）
          Expanded(
            child: Text(
              '正在执行 · 第 ${s.liveStep} 步 · ${s.elapsedSec}s'
              '${s.lastUsage != null && s.lastUsage!.cachedTokens > 0 ? ' · 命中 ${kilo(s.lastUsage!.cachedTokens)}' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ui(10.5, color: T.accent)),
          ),
        ],
      ),
    );
  }

  String _short(Object? v) {
    final t = v.toString().replaceAll('\n', ' ');
    return t.length <= 28 ? t : '${t.substring(0, 28)}…';
  }

  // ---- 输入区 ----

  Widget _composer() {
    final canSend = !_busy && s.availableModels.isNotEmpty && s.currentProject != null;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: T.inkLineFaint)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 2),
              child: Text(
                '${s.pipelineRunning ? '多 Agent 连写中' : '深度求索中'} · ${s.elapsedSec}s'
                '${s.pipelineDone > 0 ? ' · 已完成 ${s.pipelineDone} 章' : ''}',
                style: ui(10, color: T.accent),
              ),
            ),
          // 宣纸一块 + 毛边墨框：输入区就是这张纸，不是"网页里的输入框"。
          // 底色必须在 CustomPaint 外面 —— painter 画在 child 之下，会被填色盖掉。
          Container(
            decoration: BoxDecoration(
              color: T.surface,
              borderRadius: BorderRadius.circular(9),
            ),
            child: CustomPaint(
              painter: const InkLineBorder(radius: 9, color: T.inkLine, seed: 29),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
                child: Column(
                children: [
                  TextField(
                    controller: _instruction,
                    focusNode: _focus,
                    maxLines: 12,
                    // 给足高度：太矮的话这块面板看着像"顺手放的一个小框"
                    minLines: 4,
                    style: ui(13.5, height: 1.85),
                    cursorColor: T.accent,
                    decoration: const InputDecoration(
                      // 毛笔字的提示，和全站的题签同一种笔
                      hintText: '请尽情吩咐在下',
                      hintStyle: TextStyle(
                        fontFamily: 'MaShanZheng',
                        fontFamilyFallback: ['KaiTi', '楷体', 'SimSun'],
                        fontSize: 19,
                        height: 1.4,
                        color: T.textFaint,
                      ),
                      border: InputBorder.none,
                      filled: false,
                      isCollapsed: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _plusMenu(),
                      const SizedBox(width: 6),
                      if (s.allowDangerous)
                        Tooltip(
                          message: '危险操作已放行（点 + 关闭）',
                          child: const BrushIcon(Icons.gpp_maybe, size: 15, color: T.red),
                        ),
                      const Spacer(),
                      Flexible(child: ModelPickerButton(state: s)),
                      const SizedBox(width: 8),
                      _sendButton(canSend),
                    ],
                  ),
                  ],
                ),
              ),
            ),
          ),
          // 没配模型是硬故障，必须说；其余提示不占地方
          if (s.availableModels.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 5, left: 3),
              child: Text('还没有配置模型 —— 到「设置」页加一个',
                  style: ui(9, color: T.textFaint)),
            ),
        ],
      ),
    );
  }

  Widget _plusMenu() {
    return PopupMenuButton<String>(
      tooltip: '更多',
      padding: EdgeInsets.zero,
      splashRadius: 15,
      color: T.surfaceAlt,
      position: PopupMenuPosition.over,
      onSelected: (v) {
        switch (v) {
          case 'danger':
            setState(() => s.allowDangerous = !s.allowDangerous);
          case 'knowledge':
            showKnowledgeDialog(context, s);
          case 'skills':
            showSkillsDialog(context, s);
          case 'auto2':
            _startAuto(2);
          case 'auto3':
            _startAuto(3);
          case 'auto5':
            _startAuto(5);
          case 'clear':
            _clearChat();
        }
      },
      itemBuilder: (_) => [
        _menu('knowledge', Icons.local_library_outlined, '知识库', ''),
        _menu('skills', Icons.extension_outlined, '技能包', ''),
        const PopupMenuDivider(height: 6),
        _menu('auto2', Icons.auto_awesome, '自动写 2 章', '用上面的话'),
        _menu('auto3', Icons.auto_awesome, '自动写 3 章', ''),
        _menu('auto5', Icons.auto_awesome, '自动写 5 章', ''),
        const PopupMenuDivider(height: 6),
        _menu('danger', Icons.gpp_maybe_outlined, '允许危险操作',
            s.allowDangerous ? '已开' : '默认关'),
        if (s.agentTurns.isNotEmpty)
          _menu('clear', Icons.delete_sweep_outlined, '清空会话',
              '${s.agentTurns.length} 轮'),
      ],
      child: Container(
        key: const ValueKey('agent-plus'),
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: T.surfaceHover,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: T.inkLine),
        ),
        child: const BrushIcon(Icons.add, size: 15, color: T.textDim),
      ),
    );
  }

  PopupMenuItem<String> _menu(String value, IconData icon, String label, String trailing) {    return PopupMenuItem<String>(
      value: value,
      height: 34,
      child: Row(
        children: [
          BrushIcon(icon, size: 14, color: T.textFaint),
          const SizedBox(width: 8),
          Text(label, style: ui(12, color: T.text)),
          const Spacer(),
          if (trailing.isNotEmpty)
            Text(trailing, style: ui(9.5, color: T.textFaint)),
        ],
      ),
    );
  }

  Widget _sendButton(bool canSend) {
    final running = _busy;
    final active = running || canSend;
    return Tooltip(
      message: running ? '中断' : '发送（Ctrl+Enter）',
      child: GestureDetector(
        onTap: running ? _stop : (canSend ? _send : null),
        child: AnimatedScale(
          scale: active ? 1 : 0.94,
          duration: M.fast,
          curve: M.curve,
          child: AnimatedContainer(
            duration: M.fast,
            curve: M.curve,
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: running
                  ? T.red.withValues(alpha: 0.92)
                  : (active ? T.accent : T.surfaceHover),
              shape: BoxShape.circle,
              // 能发的时候有一圈暖光，不能用的时候彻底安静
              boxShadow: active
                  ? [
                      BoxShadow(
                        color: (running ? T.red : T.accent)
                            .withValues(alpha: 0.25),
                        blurRadius: 10,
                        spreadRadius: 1,
                      ),
                    ]
                  : null,
            ),
            child: BrushIcon(
              running ? Icons.stop_rounded : Icons.arrow_upward_rounded,
              size: 16,
              color: running
                  ? T.onAccent
                  : (active ? T.onAccent : T.textFaint),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _clearChat() async {
    if (s.agentRunning) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        title: Text('清空会话', style: ui(14, weight: FontWeight.w600)),
        content: Text(
          '这本书的 ${s.agentTurns.length} 轮对话会从磁盘上删掉，模型之后也不再有这些上下文。\n'
          '正文与设定不受影响。',
          style: ui(11.5, color: T.textDim, height: 1.7),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('清空', style: ui(12, color: T.red)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final done = await s.clearAgentChat();
    if (!done && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('清空失败：引擎可能还是旧版本', style: ui(12))),
      );
    }
  }

}

/// 一轮对话的外壳：鼠标移上来才显示「删除这一轮」，
/// 平时不打扰阅读，也不给误触的机会。
class _TurnCard extends StatefulWidget {
  const _TurnCard({
    required this.children,
    required this.onDelete,
    required this.onRetry,
    this.cost = '',
  });

  final List<Widget> children;
  final VoidCallback onDelete;
  final VoidCallback onRetry;

  /// 这一轮的耗时与用量，已经排好版（"2.7s · 入 6.6k · 出 0.2k"）。空 = 老数据，不显示
  final String cost;

  @override
  State<_TurnCard> createState() => _TurnCardState();
}

class _TurnCardState extends State<_TurnCard> {
  bool _hover = false;

  /// 只留图标，文字进 Tooltip。
  ///
  /// 原来「重新填入」「删除这一轮」是带文字的，加上左边那串记账
  /// （`1m06s · 入 253.4k · 出 7.8k · 命中 223.9k`），窄一点的窗口直接
  /// OVERFLOWED BY 19 PIXELS —— 一行里塞了三个不可收缩块，必然溢出。
  Widget _action(IconData icon, String label, VoidCallback onTap) {
    return Tooltip(
      message: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.only(bottom: 6, left: 8),
          child: BrushIcon(icon, size: 12, color: T.textFaint),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...widget.children,
          if (_hover)
            Row(
              children: [
                // 开销吃掉剩余宽度、按钮靠右。
                // 用 Expanded 而不是 Flexible + Spacer：那两者的 flex 都是 1，
                // 会平分剩余空间，记账只拿到一半就被省略掉，反而更难读。
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Text(
                      widget.cost,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(9, color: T.textFaint),
                    ),
                  ),
                ),
                _action(Icons.refresh, '重新填入', widget.onRetry),
                const SizedBox(width: 4),
                _action(Icons.delete_outline, '删除这一轮', widget.onDelete),
                const SizedBox(width: 2),
              ],
            ),
        ],
      ),
    );
  }
}

/// 执行过程折叠块：跑的时候展开，跑完默认收起。
/// 之前十几步全铺在对话里，把「用户说了什么、结论是什么」淹掉了。
class _ProcessBlock extends StatefulWidget {
  const _ProcessBlock({
    required this.rows,
    required this.count,
    required this.initiallyOpen,
  });

  final List<Widget> rows;
  final int count;
  final bool initiallyOpen;

  @override
  State<_ProcessBlock> createState() => _ProcessBlockState();
}

class _ProcessBlockState extends State<_ProcessBlock> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _open = !_open),
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                BrushIcon(_open ? Icons.expand_less : Icons.expand_more,
                    size: 13, color: T.textFaint),
                const SizedBox(width: 3),
                Flexible(
                  child: Text('执行过程 · ${widget.count} 步',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(9.5, color: T.textFaint)),
                ),
                const SizedBox(width: 5),
                Text(_open ? '收起' : '展开',
                    style: ui(8.5, color: T.textFaint.withValues(alpha: 0.7))),
              ],
            ),
          ),
        ),
        if (_open)
          Container(
            margin: const EdgeInsets.only(left: 2, bottom: 6),
            padding: const EdgeInsets.only(left: 8),
            decoration: const BoxDecoration(
              border: Border(left: BorderSide(color: T.border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: widget.rows,
            ),
          ),
      ],
    );
  }
}

/// 子代理观察台：一个能整个摊开的容器。
///
/// 时间线里的「委派给 X / X 返回」是流水账，只够当索引。子代理最容易出的
/// 那几件事 —— 跑很久只吐几个字、被预算掐断、调用直接失败 —— 全藏在那两行背后。
/// 这里按「每一次调用」列出来，每条能单独展开：任务、思考、输出原文、怎么收的尾。
class _SubAgentConsole extends StatefulWidget {
  const _SubAgentConsole({required this.runs, this.running = false});

  final List<SubAgentRun> runs;
  final bool running;

  @override
  State<_SubAgentConsole> createState() => _SubAgentConsoleState();
}

class _SubAgentConsoleState extends State<_SubAgentConsole> {
  bool _open = true;

  @override
  Widget build(BuildContext context) {
    final runs = widget.runs;
    if (runs.isEmpty) return const SizedBox.shrink();
    final bad = runs.where((r) => r.failed).length;
    final idle = runs.where((r) => r.emptyHanded).length;
    final live = widget.running && runs.any((r) => !r.done);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: T.surfaceAlt.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
            color: bad > 0 ? T.red.withValues(alpha: 0.42) : T.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _open = !_open),
            borderRadius: BorderRadius.circular(7),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
              child: Row(
                children: [
                  BrushIcon(Icons.account_tree_outlined,
                      size: 13, color: bad > 0 ? T.red : T.textDim),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text('子代理输出 · ${runs.length} 次',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(10.5,
                            color: bad > 0 ? T.red : T.textDim,
                            weight: FontWeight.w600)),
                  ),
                  if (bad > 0) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text('$bad 个没干成',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9.5, color: T.red)),
                    ),
                  ] else if (idle > 0) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text('$idle 个空手',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9.5, color: T.textFaint)),
                    ),
                  ],
                  const Spacer(),
                  if (live)
                    const Padding(
                      padding: EdgeInsets.only(right: 6),
                      child: SizedBox(
                        width: 9,
                        height: 9,
                        child: CircularProgressIndicator(
                            strokeWidth: 1.3, color: T.accent),
                      ),
                    ),
                  BrushIcon(_open ? Icons.expand_less : Icons.expand_more,
                      size: 13, color: T.textFaint),
                ],
              ),
            ),
          ),
          if (_open)
            Padding(
              padding: const EdgeInsets.fromLTRB(9, 0, 9, 7),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final r in runs) _SubAgentEntry(key: ValueKey(r.call), run: r),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 观察台里的一行：一次委派。点开看它到底拿到了什么、交回了什么。
class _SubAgentEntry extends StatefulWidget {
  const _SubAgentEntry({super.key, required this.run});

  final SubAgentRun run;

  @override
  State<_SubAgentEntry> createState() => _SubAgentEntryState();
}

class _SubAgentEntryState extends State<_SubAgentEntry> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final r = widget.run;
    final color = r.failed ? T.red : (r.done ? T.green : T.textFaint);
    // **未完成时也要显示字数**。以前只写「输出中」，正文一个字都没进来时
    // 和「正在飞速产出」长得一模一样 —— 用户没法判断是卡住了还是在写。
    // 数字在涨 = 流式通着；一直 0 = 流式断了。这一行就是给这件事用的。
    final live = r.body.trim().length;
    final meta = <String>[
      if (r.done)
        '${fmtNum(r.chars)} 字'
      else
        live > 0 ? '输出中 · ${fmtNum(live)} 字' : '等待首字…',
      if (r.subSteps > 0) '${r.subSteps} 步',
      if (r.elapsedMs > 0) '${(r.elapsedMs / 1000).toStringAsFixed(1)}s',
      if (r.stop.isNotEmpty) r.stop,
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _open = !_open),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Container(
                      width: 6,
                      height: 6,
                      decoration:
                          BoxDecoration(color: color, shape: BoxShape.circle),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // **两个 Text 都不能硬占宽**：窄面板里
                        // `正文` + `drafter@ch050` 会把 Row 顶出右边界
                        // （截图里的 BOTTOM OVERFLOW 就是这一带）。
                        Row(
                          children: [
                            Flexible(
                              child: Text(r.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: ui(10.5,
                                      color: color, weight: FontWeight.w600)),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(r.call,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: ui(8.5, color: T.textFaint)),
                            ),
                          ],
                        ),
                        if (meta.isNotEmpty)
                          Text(meta, style: ui(9, color: T.textFaint)),
                        if (!_open && r.task.isNotEmpty)
                          Text(r.task,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ui(9,
                                  color: T.textFaint.withValues(alpha: 0.75))),
                      ],
                    ),
                  ),
                  BrushIcon(_open ? Icons.expand_less : Icons.expand_more,
                      size: 12, color: T.textFaint),
                ],
              ),
            ),
          ),
          if (_open) ...[
            if (r.task.isNotEmpty) _field('任务', r.task),
            if (r.thinking.isNotEmpty) _field('思考', r.thinking, dim: true),
            _field(r.done ? '返回' : '输出',
                r.body.isEmpty ? '（还没吐字 —— 如果这段一直空着，就是流式断了）' : r.body),
            if (r.failed)
              Padding(
                padding: const EdgeInsets.only(top: 3, left: 13),
                child: Text('它没有正常完成：${r.stop}',
                    style: ui(9.5, color: T.red, height: 1.5)),
              ),
          ],
        ],
      ),
    );
  }

  /// 一段带标签的原文：自己滚，别把整块撑开。
  Widget _field(String label, String text, {bool dim = false}) {
    return Container(
      margin: const EdgeInsets.only(top: 3, left: 13),
      padding: const EdgeInsets.only(left: 8),
      decoration: const BoxDecoration(
        border: Border(left: BorderSide(color: T.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: ui(8.5, color: T.textFaint)),
          const SizedBox(height: 1),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: SingleChildScrollView(
              child: SelectableText(
                text,
                style: ui(10,
                    color: dim ? T.textFaint : T.textDim, height: 1.7),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 往上翻之后出现的「回到底部」。
class _JumpToBottom extends StatelessWidget {
  const _JumpToBottom({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '回到最新',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: T.surfaceAlt,
            shape: BoxShape.circle,
            border: Border.all(color: T.inkLine),
            boxShadow: const [
              BoxShadow(color: Color(0x33000000), blurRadius: 6, offset: Offset(0, 2)),
            ],
          ),
          child: const BrushIcon(Icons.arrow_downward, size: 14, color: T.textDim),
        ),
      ),
    );
  }
}

String fmtNum(int n) {
  final s = n.toString();
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
    buf.write(s[i]);
  }
  return buf.toString();
}

/// 长结论默认收起：正文不该整段倒进会话区。
/// 超过 700 字只显示开头，点「展开全文」才看全。
/// 模型偶尔把工具调用写成自家语法（<||DSML|| …>）当正文吐回来。
/// 老会话里已经存进去了，渲染时统一过滤掉——文件不动，界面不显示。
String stripToolMarkup(String text) {
  if (!text.contains('||DSML||')) return text;
  final kept = text
      .split('\n')
      .where((line) => !line.contains('||DSML||'))
      .join('\n');
  return kept.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

class _AnswerText extends StatefulWidget {
  const _AnswerText(this.text,
      {this.collapse = true, this.onLink, this.live = false});

  final String text;
  /// 正在跑的时候不折叠：否则一边吐字一边被截断，像输出不全
  final bool collapse;

  /// 软链接：`[[k004]]` 开知识库，`[[ch012@原文]]` 跳正文
  final void Function(String target)? onLink;

  /// 流式进行中：Markdown 还没闭合（`**`、代码块、`[[链接` 都是半截），
  /// 这时渲染 Markdown 必然错乱，还会随每一帧重新解析而抖动。
  /// 先按纯文本吐，收尾后再渲染成 Markdown。
  final bool live;

  @override
  State<_AnswerText> createState() => _AnswerTextState();
}

class _AnswerTextState extends State<_AnswerText> {
  @override
  Widget build(BuildContext context) {
    final text = stripToolMarkup(widget.text);
    // **不折叠**（用户明确要求）。之前 700 字以上只显示前 320 字，
    // 读一段长分析得先点「展开全文」—— 折叠没省下多少地方（滚动条本来就有），
    // 却在每次阅读时多收一次点击，还让人以为输出被截断了。
    if (widget.live) {
      // 流式中途只吐纯文本：半截的 ** / [[ / <answer> 渲染出来都是乱的
      return SelectableText(text, style: ui(12.5, height: 1.72, color: T.text));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final part in splitXmlMessage(text)) _part(part),
      ],
    );
  }

  /// 按段渲染。没有标签的老消息就是一个 answer 段，和后端行为一致。
  Widget _part(MsgPart p) {
    switch (p.kind) {
      case MsgPartKind.artifacts:
        return _artifactSection(p.body);
      case MsgPartKind.thinking:
        // 思考不抢正文的位置：压成淡色小字，前面一条竖线
        return Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.only(left: 9),
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: T.inkLine, width: 2)),
          ),
          child: MdText(p.body,
              onLink: null, style: ui(12, color: T.textFaint, height: 1.7)),
        );
      case MsgPartKind.answer:
      case MsgPartKind.text:
        return MdText(p.body, onLink: widget.onLink);
    }
  }

  /// `<artifacts>` 段：一行一个引用，渲染成可点的 chip。
  Widget _artifactSection(String body) {
    final refs = parseArtifactLines(body);
    if (refs.isEmpty) return const SizedBox.shrink();
    // **Wrap 不会截断 child**：它只决定换行位置，单个 child 比整行还宽时照样溢出。
    // 模型给的标题常常三十几个字（`04 行文逻辑四层 + 详略主次（治流水账与过度修饰）`），
    // 一个 chip 就能顶出 `RIGHT OVERFLOWED BY 20 PIXELS`。
    // 所以给每个 chip 一个「不超过 Wrap 宽度」的硬上限，文字再长走省略号。
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 2),
      child: LayoutBuilder(builder: (ctx, box) {
        final maxW = box.maxWidth.isFinite ? box.maxWidth : 320.0;
        return Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final r in refs)
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxW),
                child: InkWell(
                  onTap: widget.onLink == null ? null : () => widget.onLink!(r.id),
                  borderRadius: BorderRadius.circular(5),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: T.accentSoft,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: T.accent.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        BrushIcon(
                            r.isChapter
                                ? Icons.article_outlined
                                : Icons.library_books_outlined,
                            size: 12,
                            color: T.accent),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            '${r.label} ${r.id}'.trim(),
                            style: ui(11, color: T.accent),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      }),
    );
  }
}

/// 一条过程记录：默认两行，点开就地展开完整内容（折叠而不是弹窗）。
class _ActivityRow extends StatefulWidget {
  const _ActivityRow({
    required this.icon,
    required this.label,
    required this.detail,
    required this.body,
    required this.color,
  });

  final IconData icon;
  final String label;
  final String detail;
  final String body;
  final Color color;

  @override
  State<_ActivityRow> createState() => _ActivityRowState();
}

class _ActivityRowState extends State<_ActivityRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final openable = widget.body.trim().length > 20;
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: BrushIcon(widget.icon, size: 13, color: widget.color),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: RichText(
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            text: TextSpan(
              children: [
                TextSpan(
                  text: widget.label,
                  style: ui(11.5,
                      color: widget.color, weight: FontWeight.w600),
                ),
                if (widget.detail.isNotEmpty)
                  TextSpan(
                    text: '  ${widget.detail}',
                    style: ui(10.5, color: T.textFaint),
                  ),
              ],
            ),
          ),
        ),
        if (openable)
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 1),
            child: BrushIcon(
              _open ? Icons.expand_less : Icons.expand_more,
              size: 13,
              color: T.textFaint,
            ),
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          openable
              ? InkWell(
                  onTap: () => setState(() => _open = !_open),
                  borderRadius: BorderRadius.circular(4),
                  child: row,
                )
              : row,
          if (_open)
            Container(
              margin: const EdgeInsets.only(top: 4, left: 20),
              padding: const EdgeInsets.only(left: 8),
              decoration: const BoxDecoration(
                border: Border(left: BorderSide(color: T.border)),
              ),
              child: SelectableText(
                widget.body,
                style: ui(10.5, color: T.textDim, height: 1.7),
              ),
            ),
        ],
      ),
    );
  }
}

/// 会话索引：以**用户消息**为锚点的一列刻度。
///
/// 长会话翻起来很痛苦 —— 拖滚动条只能估个大概位置。这里把每一轮的
/// 用户原话竖着排一列，平时只露一条细刻度（不占地方），
/// 鼠标靠近展开成可点的目录，点一下滚到那一轮。
class _TurnIndex extends StatefulWidget {
  const _TurnIndex({required this.turns, required this.onJump});

  final List<ChatTurn> turns;
  final void Function(int index) onJump;

  @override
  State<_TurnIndex> createState() => _TurnIndexState();
}

class _TurnIndexState extends State<_TurnIndex> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _open = true),
      onExit: (_) => setState(() => _open = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        width: _open ? 238 : 22,
        alignment: Alignment.centerRight,
        child: _open ? _panel() : _ticks(),
      ),
    );
  }

  Widget _ticks() {
    final n = widget.turns.length;
    final shown = n > 44 ? 44 : n;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < shown; i++)
          Container(
            width: i == shown - 1 ? 9 : 6,
            height: 2,
            margin: const EdgeInsets.symmetric(vertical: 2.2),
            decoration: BoxDecoration(
              color: T.textFaint.withValues(alpha: i == shown - 1 ? 0.55 : 0.3),
              borderRadius: BorderRadius.circular(1),
            ),
          ),
      ],
    );
  }

  Widget _panel() {
    // 必须架在 Material 上：InkWell 的 hover 高亮与水波纹都靠它，
    // 裸 Container 里放 InkWell 是点得出事、但一点反馈都没有。
    return Container(
      margin: const EdgeInsets.only(right: 2, top: 2, bottom: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        boxShadow: const [
          BoxShadow(color: Color(0x2A000000), blurRadius: 14, offset: Offset(0, 4)),
        ],
      ),
      child: Material(
        color: T.surfaceAlt,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: T.border),
          ),
          child: ListView.builder(
            padding: EdgeInsets.zero,
            itemCount: widget.turns.length,
            itemBuilder: (ctx, i) {
              final t = widget.turns[i];
              final line =
                  t.instruction.replaceAll(RegExp(r'\s+'), ' ').trim();
              return InkWell(
                onTap: () => widget.onJump(i),
                // 悬停/点击都用主题色派生，深色浅色两套主题下都不会突兀
                hoverColor: T.inkSoft,
                splashColor: T.accent.withValues(alpha: 0.10),
                highlightColor: T.accent.withValues(alpha: 0.06),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          line,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(11, color: T.textDim),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        width: 10,
                        height: 2,
                        color: T.textFaint.withValues(alpha: 0.45),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
