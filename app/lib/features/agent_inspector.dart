import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/theme.dart';
import '../widgets/collapsible.dart';
import '../core/ink_icons.dart';

/// Agent 面板的诊断抽屉：审阅 / 上下文构成 / 请求日志 / 运行轨迹。
///
/// 这些东西平时不该占着对话区的地方 —— 聊天界面里塞四个折叠块，等于把正文挤走。
/// 需要排查时从右上角点开，四个块都在，位置不丢。
class AgentInspectorDialog extends StatelessWidget {
  const AgentInspectorDialog({super.key, required this.state});

  final AppState state;

  static Future<void> show(BuildContext context, AppState state) async {
    // 打开前先刷一次：请求日志 / 运行轨迹平时不加载，
    // 不主动拉就只能看到上一次的（或者空的）——「点开全是暂无」就是这么来的。
    await Future.wait([state.loadRuns(), state.loadTraces()]);
    if (!context.mounted) return;
    return showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.28),
      builder: (_) => AgentInspectorDialog(state: state),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final w = (size.width - 80).clamp(320.0, 620.0);
    final h = (size.height - 120).clamp(320.0, 600.0);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: SizedBox(
        width: w,
        height: h,
        child: Container(
          decoration: BoxDecoration(
            color: T.bg,
            borderRadius: BorderRadius.circular(T.radius),
            border: Border.all(color: T.inkLine),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              Container(
                height: 42,
                padding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
                color: T.surface,
                child: Row(
                  children: [
                    const BrushIcon(Icons.tune, size: 15, color: T.accent),
                    const SizedBox(width: 8),
                    Text('面板详情', style: ui(13, weight: FontWeight.w600)),
                    const Spacer(),
                    IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      tooltip: '关闭',
                      iconSize: 16,
                      color: T.textFaint,
                      icon: const BrushIcon(Icons.close),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: T.border),
              Expanded(
                // 面板开着的时候「审阅」可能刚跑完、日志可能刚写完 ——
                // 不监听就永远是打开那一刻的快照，看着像数据没过来。
                child: AnimatedBuilder(
                  animation: state,
                  builder: (bctx, _) => ListView(
                    children: [
                      _review(state),
                      _context(state),
                      _log(state),
                      _trace(context, state),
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

  Widget _review(AppState s) {
    final r = s.reviewResult;
    final issues = ((r?['issues'] as List?) ?? [])
        .map((e) => (e as Map).cast<String, dynamic>())
        .toList();
    final hard = issues.where((i) => i['severity'] == 'hard').length;

    String trailing = '未审阅';
    if (s.reviewRunning) {
      trailing = '审阅中…';
    } else if (s.reviewError != null) {
      trailing = '失败';
    } else if (r != null) {
      trailing = hard > 0 ? '$hard 处硬问题' : (issues.isEmpty ? '通过' : '${issues.length} 处建议');
    }

    return Collapsible(
      title: '审阅',
      trailing: trailing,
      icon: Icons.fact_check_outlined,
      maxHeight: 260,
      initiallyOpen: r != null || s.reviewError != null,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (s.reviewError != null)
              Text(s.reviewError!, style: ui(10.5, color: T.red, height: 1.6)),
            if (r != null && issues.isEmpty && s.reviewError == null)
              Text('没有发现硬问题。', style: ui(10.5, color: T.green)),
            for (final i in issues.take(8))
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          margin: const EdgeInsets.only(top: 4, right: 6),
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i['severity'] == 'hard' ? T.red : T.accent,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            '${i['detail']}',
                            style: ui(10.5,
                                color: i['severity'] == 'hard' ? T.text : T.textDim,
                                height: 1.55),
                          ),
                        ),
                      ],
                    ),
                    if ((i['quote'] ?? '').toString().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(left: 11, top: 2),
                        child: Text('「${i['quote']}」',
                            style: ui(9.5, color: T.textFaint),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _context(AppState s) {
    final blocks = s.contextBlocks;
    return Collapsible(
      title: '上下文构成',
      trailing: blocks.isEmpty ? '由 Agent 自带' : '${s.contextChars} 字 / ${blocks.length} 块',
      icon: Icons.layers_outlined,
      maxHeight: 280,
      initiallyOpen: blocks.isNotEmpty,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(28, 4, 14, 10),
        child: Column(
          children: [
            for (final b in blocks)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Row(
                  children: [
                    Expanded(
                      child: Text('${b['name']}',
                          style: ui(10.5, color: T.textDim),
                          overflow: TextOverflow.ellipsis),
                    ),
                    Text('${b['chars']}', style: ui(10, color: T.textFaint)),
                  ],
                ),
              ),
            if (blocks.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  'Agent 模式下上下文由模型按需拉取：\n它先调 get_setting，再决定读哪一章。',
                  style: ui(10.5, color: T.textFaint, height: 1.7),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _log(AppState s) {
    final runs = s.recentRuns;
    return Collapsible(
      title: '请求日志',
      trailing: runs.isEmpty ? '暂无' : '最近 ${runs.length} 条',
      icon: Icons.receipt_long_outlined,
      maxHeight: 260,
      initiallyOpen: runs.isNotEmpty,
      child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        shrinkWrap: true,
        itemCount: runs.length,
        itemBuilder: (_, i) {
          final r = runs[i];
          // 三个判据一起看：`cut` 非空 = 这一轮没说完；`end=eof` = 上游没发
          // 结束帧就关了连接；`ok=false` = 真的报错。以前只显示后者的
          // 绿/红点，前两种一律是绿的 —— 那正是「莫名截断」看不见的原因。
          final cut = r.cut;
          final broke = cut.isNotEmpty || r.streamEnd == 'eof';
          // 入出都 0 不是「没花钱」，是**这一轮没拿到 usage 帧**（流在
          // usage 之前就结束了）。原样打 `0↑0↓` 会被当成统计坏了。
          final noUsage = r.inputTokens == 0 && r.outputTokens == 0;
          return Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Tooltip(
              message: 'finish=${r.finish.isEmpty ? '(未收到)' : r.finish}'
                  ' · end=${r.streamEnd.isEmpty ? '-' : r.streamEnd}'
                  ' · ${r.durationMs}ms'
                  '${noUsage ? ' · usage 未返回（流提前结束）' : ''}'
                  '${r.cut.isEmpty ? '' : ' · cut=${r.cut}'}',
              child: Row(
                children: [
                  Container(
                    width: 5,
                    height: 5,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: (r.ok && !broke) ? T.green : T.red,
                    ),
                  ),
                  const SizedBox(width: 7),
                  SizedBox(
                    width: 86,
                    child: Text(r.task,
                        style: ui(10, color: T.textDim),
                        overflow: TextOverflow.ellipsis),
                  ),
                  Expanded(
                    child: Text(r.model,
                        style: ui(9.5, color: T.textFaint),
                        overflow: TextOverflow.ellipsis),
                  ),
                  Text(noUsage
                          ? '未记账'
                          : '${_k(r.inputTokens)}↑${_k(r.outputTokens)}↓',
                      style: ui(9.5,
                          color: noUsage ? T.accent : T.textFaint)),
                  if (r.cachedTokens > 0) ...[
                    const SizedBox(width: 4),
                    Text('cache ${_k(r.cachedTokens)}',
                        style: ui(9, color: T.green)),
                  ],
                  if (broke) ...[
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(cut.isEmpty ? '断流' : cut,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9, color: T.red)),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _trace(BuildContext context, AppState s) {
    final runs = s.traces;
    // 拉到多少给多少；到上限就说明「更早的还没取」，给一个入口。
    // 以前这里写死 12 条，更早的运行永远翻不到。
    final canMore = runs.length >= s.traceLimit;
    return Collapsible(
      title: '运行轨迹',
      trailing: runs.isEmpty ? '暂无' : '最近 ${runs.length} 次',
      icon: Icons.route_outlined,
      maxHeight: 240,
      initiallyOpen: runs.isNotEmpty,
      child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        shrinkWrap: true,
        itemCount: runs.length + (canMore ? 1 : 0),
        itemBuilder: (_, i) {
          if (i >= runs.length) {
            return InkWell(
              onTap: () => s.loadTraces(limit: s.traceLimit + 20),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Text('加载更早的运行…（已显示 ${runs.length} 次）',
                    style: ui(9.5, color: T.accent)),
              ),
            );
          }
          final r = runs[i];
          final id = '${r['run'] ?? ''}';
          // 引擎给的是聚合后的真实字段（steps / total_in / total_out /
          // elapsed_ms）。以前后端只回 run/id/bytes/ts，这里照着读就成了
          // `null 步 null↑null↓ 0s` —— 所以每个数都要有兜底。
          final steps = _num(r['steps']);
          final tin = _num(r['total_in']);
          final tout = _num(r['total_out']);
          final ms = _num(r['elapsed_ms']);
          final cuts = _num(r['cuts']);
          final done = r['done'] == true;
          final bad = cuts > 0;
          final instruction = '${r['instruction'] ?? ''}';
          return InkWell(
            onTap: () => _openTrace(context, s, id),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  const BrushIcon(Icons.chevron_right, size: 12, color: T.textFaint),
                  const SizedBox(width: 2),
                  // 截断 / 未完成要**在这一行就看出来**，不然还得逐个点开。
                  Container(
                    width: 5,
                    height: 5,
                    margin: const EdgeInsets.only(right: 5),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: bad
                          ? T.red
                          : (done ? T.green : T.accent),
                    ),
                  ),
                  Flexible(
                    child: Text(id.length > 13 ? id.substring(5) : id,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(9.5, color: T.textDim)
                            .copyWith(fontFamily: 'Consolas')),
                  ),
                  if (instruction.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(instruction,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9, color: T.textFaint)),
                    ),
                  ] else
                    const Spacer(),
                  Flexible(
                    child: Text('$steps 步',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ui(9.5, color: T.textFaint)),
                  ),
                  const SizedBox(width: 8),
                  // `~` = 从账本按时间窗估算的（老 run 的 done 行没有 usage）。
                  // 不加这个记号，用户会拿它跟轮次账本对账然后发现对不上。
                  Text('${r['estimated'] == true ? '~' : ''}'
                      '${_k(tin)}↑${_k(tout)}↓',
                      style: ui(9.5, color: T.textFaint)),
                  const SizedBox(width: 8),
                  Text('${(ms / 1000).toStringAsFixed(0)}s',
                      style: ui(9.5, color: T.textFaint)),
                  if (bad) ...[
                    const SizedBox(width: 6),
                    Text('$cuts 处截断', style: ui(9, color: T.red)),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _openTrace(BuildContext context, AppState s, String runId) async {
    final p = s.currentProject;
    if (p == null || runId.isEmpty) return;
    List<Map<String, dynamic>> events;
    try {
      events = await s.client.traceDetail(p.id, runId);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e', style: ui(12))));
      }
      return;
    }
    if (!context.mounted) return;

    await showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: T.surfaceAlt,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(T.radius),
          side: const BorderSide(color: T.border),
        ),
        title: Row(
          children: [
            Text('轨迹', style: ui(14, weight: FontWeight.w600)),
            const SizedBox(width: 8),
            Flexible(
              child: Text(runId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ui(10.5, color: T.textFaint)
                      .copyWith(fontFamily: 'Consolas')),
            ),
          ],
        ),
        content: SizedBox(
          width: 680,
          height: 460,
          child: ListView.builder(
            itemCount: events.length,
            itemBuilder: (_, i) {
              final e = events[i];
              final type = '${e['type'] ?? ''}';
              if (type == 'start') {
                final ins = '${e['instruction'] ?? ''}'.trim();
                if (ins.isEmpty) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('指令 · $ins',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: ui(10, color: T.textDim)),
                );
              }
              // **被截断的那一步必须显眼**。整块面板存在的理由就是这个：
              // 以前它不显示，用户只能从正文里"感觉短了一截"。
              if (type == 'cut') {
                final where = '${e['where'] ?? ''}';
                final chapter = '${e['chapter'] ?? ''}';
                return Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 7),
                  decoration: BoxDecoration(
                    color: T.red.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: T.red.withValues(alpha: 0.45)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          '输出不完整 · ${e['reason'] ?? ''}'
                          '${where.isEmpty ? '' : ' · $where'}'
                          '${chapter.isEmpty ? '' : ' · $chapter'}'
                          ' · ${_num(e['chars'])} 字',
                          style: ui(10, color: T.red)),
                      const SizedBox(height: 3),
                      Text('停在「${e['tail'] ?? ''}」',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: ui(9.5, color: T.textDim, height: 1.5)),
                    ],
                  ),
                );
              }
              if (type == 'end') {
                final cuts = _num(e['cuts']);
                final stop = '${e['stop'] ?? ''}';
                final err = '${e['error'] ?? ''}';
                final bad = cuts > 0 || stop.isNotEmpty || err.isNotEmpty;
                final est = e['estimated'] == true;
                final meta = [
                  '${_num(e['steps'])} 步',
                  '${_num(e['tool_calls'])} 次工具',
                  '${est ? '~' : ''}in ${_k(_num(e['total_in']))} / '
                      'out ${_k(_num(e['total_out']))}',
                  '${(_num(e['elapsed_ms']) / 1000).toStringAsFixed(0)}s',
                  if (cuts > 0) '$cuts 处截断',
                  if (stop.isNotEmpty) '停止：$stop',
                  if (err.isNotEmpty) '错误：$err',
                ].join(' · ');
                return Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text('结束 · $meta',
                      style: ui(10.5, color: bad ? T.red : T.green)),
                );
              }
              if (type != 'step') return const SizedBox.shrink();
              final tools = ((e['tools'] as List?) ?? []).join(', ');
              return Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                decoration: BoxDecoration(
                  color: T.surface,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: T.inkLine),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('${e['seq']}',
                            style: ui(10, color: T.accent, weight: FontWeight.w600)),
                        const SizedBox(width: 6),
                        Text('${e['role']}', style: ui(10.5, color: T.textDim)),
                        if (tools.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(tools,
                                style: ui(9.5, color: T.accent)
                                    .copyWith(fontFamily: 'Consolas'),
                                overflow: TextOverflow.ellipsis),
                          ),
                        ] else
                          const Spacer(),
                        Text('${e['in']}↑${e['out']}↓ · ${e['ms']}ms',
                            style: ui(9.5, color: T.textFaint)),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text('${e['prompt'] ?? ''}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ui(9.5, color: T.textFaint, height: 1.5)),
                    if (('${e['response'] ?? ''}').isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text('→ ${e['response']}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: ui(9.5, color: T.textDim, height: 1.5)),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text('关闭', style: ui(13, color: T.textDim)),
          ),
        ],
      ),
    );
  }
}

/// 面板底部的用量条。显示的是**所有模型累计**，不是最近一次请求 ——
/// 换模型不清零，点一下弹出各模型明细。
/// 历史累计步数：跑过的每一轮都算，不只是当前这轮。
int _totalSteps(AppState s) {
  var n = s.agentRunning ? s.liveStep : 0; // 进行中这一轮的真实步数
  for (final t in s.agentTurns) {
    // 新记录直接用引擎的步数；旧记录没有这个字段，才退回按条数估
    n += t.stepCount > 0 ? t.stepCount : t.steps.length;
  }
  return n;
}

class AgentGauge extends StatelessWidget {
  const AgentGauge({super.key, required this.state});

  final AppState state;

  /// 底部三格的口径：**账本 + 本次运行的实时增量**。
  ///
  /// 账本（`usageTotal`）要等回合结束、`persistTurn` 落库之后才有这一轮的数，
  /// 所以照着账本渲染的话，整个任务期间三格都是静止的，跑完才一次性跳上去。
  /// 运行中把引擎每一步推来的累计值叠上去，过程里就能看见消耗在涨。
  int _v(String key) {
    final base = (state.usageTotal[key] as num?)?.toInt() ?? 0;
    final u = state.lastUsage;
    // Agent 通道用的是 agentRunning，不是 generating —— 只判 generating 的话，
    // 长任务期间实时值永远叠不上去，三格一直是 0（真机上就是这样）。
    if (!(state.generating || state.agentRunning) || u == null) return base;
    final live = switch (key) {
      'inp' => u.input,
      'outp' => u.output,
      'cached' => u.cachedTokens,
      _ => 0,
    };
    return base + live;
  }

  @override
  Widget build(BuildContext context) {
    final inp = _v('inp');
    final outp = _v('outp');
    final cached = _v('cached');
    return InkWell(
      onTap: () => _openUsage(context),
      child: Container(
        height: 24,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: const BoxDecoration(
          color: T.chrome,
          border: Border(top: BorderSide(color: T.border)),
        ),
        child: Row(
          children: [
            // **三格统计 + 右侧圆饼/步数都要能收缩**：这条固定在 Agent 面板
            // 最底部（高 24，无换行余地），面板可拖到 300dp；
            // token 涨到 `999.9k`、步数到三位数时右端会顶出黄黑斜纹。
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 三项各用一种颜色，扫一眼就能分开；口径都是「本书累计」
                    _metric('输入', fmtTokens(inp), color: T.blue),
                    _divider(),
                    _metric('输出', fmtTokens(outp), color: T.green),
                    _divider(),
                    _metric('缓存', fmtTokens(cached), color: T.accent),
                  ],
                ),
              ),
            ),
            const Spacer(),
            // 上下文占用：占当前模型窗口多少
            _ContextDonut(state: state),
            const SizedBox(width: 8),
            Flexible(
              child: Tooltip(
                message: '本书累计（${state.agentTurns.length} 轮对话）',
                child: Text('${_totalSteps(state)} 步',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(9.5, color: T.textFaint)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openUsage(BuildContext context) async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final rect = Rect.fromPoints(
      box.localToGlobal(Offset.zero, ancestor: overlay),
      box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
    );
    await showMenu<void>(
      context: context,
      position: RelativeRect.fromRect(rect, Offset.zero & overlay.size),
      color: T.surfaceAlt,
      elevation: 14,
      constraints: const BoxConstraints(minWidth: 300, maxWidth: 340),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: T.borderStrong),
      ),
      items: [
        PopupMenuItem<void>(
          enabled: false,
          padding: EdgeInsets.zero,
          child: _UsagePanel(state: state),
        ),
      ],
    );
  }

  Widget _metric(String label, String value, {Color color = T.textDim}) {
    return Row(
      children: [
        Text('$label ', style: ui(9.5, color: T.textFaint)),
        Text(value, style: ui(9.5, color: color, weight: FontWeight.w600)),
      ],
    );
  }

  Widget _divider() => Container(
        width: 1,
        height: 9,
        margin: const EdgeInsets.symmetric(horizontal: 8),
        color: T.border,
      );
}

String fmtTokens(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
  return '$n';
}

class _UsagePanel extends StatelessWidget {
  const _UsagePanel({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final t = state.usageTotal;
    int v(String k) => (t[k] as num?)?.toInt() ?? 0;
    final rows = state.usageByModel;
    final height = (74 + rows.length * 34.0).clamp(120.0, 360.0);
    final cost = (t['cost'] as num?)?.toDouble() ?? 0;

    return SizedBox(
      width: 320,
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 7),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('用量明细', style: ui(11.5, weight: FontWeight.w600)),
                    const SizedBox(width: 6),
                    Text('本书累计 · 所有模型', style: ui(9, color: T.textFaint)),
                    const Spacer(),
                    if (cost > 0)
                      Text('\$${cost.toStringAsFixed(3)}',
                          style: ui(9.5, color: T.textDim)),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '输入 ${fmtTokens(v('inp'))} · 输出 ${fmtTokens(v('outp'))}'
                  ' · 缓存 ${fmtTokens(v('cached'))} · ${v('calls')} 次调用',
                  style: ui(9.5, color: T.textFaint),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: T.border),
          Expanded(
            child: rows.isEmpty
                ? Center(child: Text('还没有用量记录', style: ui(10.5, color: T.textFaint)))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: rows.length,
                    itemBuilder: (_, i) => _row(rows[i]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _row(Map<String, dynamic> r) {
    final inp = (r['inp'] as num?)?.toInt() ?? 0;
    final outp = (r['outp'] as num?)?.toInt() ?? 0;
    final cached = (r['cached'] as num?)?.toInt() ?? 0;
    final calls = (r['calls'] as num?)?.toInt() ?? 0;
    final provider = '${r['provider'] ?? ''}';
    final model = '${r['model'] ?? ''}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 5, 12, 5),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(model,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(11, color: T.textDim)),
                Text('$provider · $calls 次',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(8.5, color: T.textFaint)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text('${fmtTokens(inp)}↑ ${fmtTokens(outp)}↓',
                  style: ui(10, color: T.textDim)),
              Text(cached > 0 ? '缓存 ${fmtTokens(cached)}' : ' ',
                  style: ui(8.5, color: T.green)),
            ],
          ),
        ],
      ),
    );
  }
}

/// 圆饼用「真实 prompt_tokens」优先；没有就退回估算。
int _useActual(AppState s) =>
    s.contextActual > 0 ? s.contextActual : s.contextUsed;

/// 各部分按真实总量等比缩放，保证相加等于显示总数。
List<Map<String, dynamic>> _scaledParts(AppState s) {
  final est = s.contextUsed;
  final actual = s.contextActual;
  final k = (actual > 0 && est > 0) ? actual / est : 1.0;
  return [
    for (final p in s.contextParts)
      {
        ...p,
        'tokens': (((p['tokens'] as num?) ?? 0) * k).round(),
      },
  ];
}

/// 上下文占用圆饼：占当前模型窗口的比例。
/// 点击看构成——系统提示词 / 技能 / 历史 / 工具 / 子代理结论分别占多少。
class _ContextDonut extends StatelessWidget {
  const _ContextDonut({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final used = _useActual(state);
    final limit = state.contextLimit;
    return Tooltip(
      message: '上下文 ${fmtTokens(used)} / ${fmtTokens(limit)}（模型窗口）',
      child: InkWell(
        onTap: () => _openContext(context),
        borderRadius: BorderRadius.circular(10),
        child: SizedBox(
          width: 18,
          height: 18,
          child: CustomPaint(
            painter: _DonutPainter(
              parts: _scaledParts(state),
              used: used,
              limit: limit,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openContext(BuildContext context) async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final rect = Rect.fromPoints(
      box.localToGlobal(Offset.zero, ancestor: overlay),
      box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
    );
    await showMenu<void>(
      context: context,
      position: RelativeRect.fromRect(rect, Offset.zero & overlay.size),
      color: T.surfaceAlt,
      elevation: 14,
      constraints: const BoxConstraints(minWidth: 288, maxWidth: 320),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(T.radius),
        side: const BorderSide(color: T.border),
      ),
      items: [
        PopupMenuItem<void>(
          enabled: false,
          padding: EdgeInsets.zero,
          child: _ContextPanel(state: state),
        ),
      ],
    );
  }
}

Color _partColor(String key) => switch (key) {
      'system' => T.blue,
      'skills' => T.accent,
      'history' => T.green,
      'tools' => const Color(0xFF9A8A6A),
      'delegate' => const Color(0xFFB07A4A),
      _ => T.textFaint,
    };

class _DonutPainter extends CustomPainter {
  _DonutPainter({required this.parts, required this.used, required this.limit});

  final List<Map<String, dynamic>> parts;
  final int used;
  final int limit;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    final stroke = size.width * 0.22;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = T.border;
    canvas.drawArc(rect.deflate(stroke / 2), 0, 6.2832, false, ring);

    if (limit <= 0 || used <= 0) return;
    var start = -1.5708;
    for (final p in parts) {
      final tokens = (p['tokens'] as num?)?.toInt() ?? 0;
      if (tokens <= 0) continue;
      final sweep = (tokens / limit) * 6.2832;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.butt
        ..color = _partColor('${p['key']}');
      canvas.drawArc(rect.deflate(stroke / 2), start, sweep, false, paint);
      start += sweep;
    }
  }

  @override
  bool shouldRepaint(_DonutPainter old) =>
      old.used != used || old.limit != limit || old.parts != parts;
}

class _ContextPanel extends StatelessWidget {
  const _ContextPanel({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final used = _useActual(state);
    final limit = state.contextLimit;
    final pct = limit > 0 ? (used / limit * 100) : 0.0;
    final rows = _scaledParts(state)
        .where((p) => ((p['tokens'] as num?) ?? 0) > 0)
        .toList();

    return SizedBox(
      width: 300,
      height: (92 + rows.length * 30.0).clamp(120.0, 320.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('上下文占用', style: ui(11.5, weight: FontWeight.w600)),
                    const Spacer(),
                    Text('${pct.toStringAsFixed(1)}%',
                        style: ui(11, color: T.accent, weight: FontWeight.w600)),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                    '${fmtTokens(used)} / ${fmtTokens(limit)} token'
                    '${state.contextActual > 0 ? ' · 实测' : ' · 估算'}',
                    style: ui(9.5, color: T.textFaint)),
                const SizedBox(height: 2),
                Text('剩余 ${fmtTokens((limit - used).clamp(0, limit))} token',
                    style: ui(9.5, color: T.textFaint)),
              ],
            ),
          ),
          const Divider(height: 1, color: T.border),
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text('还没有跑过对话',
                        style: ui(10.5, color: T.textFaint)))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: rows.length,
                    itemBuilder: (_, i) => _row(rows[i], used),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _row(Map<String, dynamic> p, int used) {
    final tokens = (p['tokens'] as num?)?.toInt() ?? 0;
    final share = used > 0 ? tokens / used : 0.0;
    final color = _partColor('${p['key']}');
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(width: 7, height: 7,
                  decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
              const SizedBox(width: 7),
              Flexible(
                child: Text('${p['label']}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(10.5, color: T.textDim)),
              ),
              const Spacer(),
              Text(fmtTokens(tokens), style: ui(10, color: T.textDim)),
              const SizedBox(width: 6),
              Text('${(share * 100).toStringAsFixed(0)}%',
                  style: ui(9, color: T.textFaint)),
            ],
          ),
          const SizedBox(height: 3),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: share.clamp(0.0, 1.0),
              minHeight: 3,
              backgroundColor: T.border,
              valueColor: AlwaysStoppedAnimation(color),
            ),
          ),
        ],
      ),
    );
  }
}

/// JSON 里的数字可能是 int / double / null —— 聚合字段一律走这里，
/// 免得界面上再出现 `null 步`。
int _num(Object? v) => v is num ? v.toInt() : 0;

/// 大数缩写：1234 → 1.2k，1234567 → 1.2M。token 动辄七位数，原样打会撑破行宽。
String _k(int n) {
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
  return '$n';
}
