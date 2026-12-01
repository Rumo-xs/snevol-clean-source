import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/ink_icons.dart';
import '../core/models.dart';
import '../core/theme.dart';

/// 「AI 正在干什么」独立弹窗。
///
/// 背景（2026-11-20 用户截图）：对话区把 write_chapters 的几十条
/// `sub_note`（「ch039 分段写作」「已发出请求」「润色…」）平铺成一条时间线，
/// 看不出**哪个任务派给了谁、做到哪一步**。这里把同一轮里的委派按
/// `delegate_start / delegate_done` 聚合成任务卡，进度挂在各自卡下面。
///
/// 两只手都在这里：正文写作器（drafter）与剧情生成器（plotter）；
/// 只读取证的 researcher / editor / continuity 也收进来，但排到最后。
class AgentTasksDialog extends StatelessWidget {
  const AgentTasksDialog({super.key, required this.state});

  final AppState state;

  static Future<void> show(BuildContext context, AppState state) async {
    return showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.28),
      builder: (_) => AgentTasksDialog(state: state),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final w = (size.width - 80).clamp(420.0, 860.0);
    final h = (size.height - 120).clamp(320.0, 680.0);
    final runs = state.allSubRuns;
    final active = runs.where((r) => !r.done).length;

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
                height: 44,
                padding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
                color: T.surface,
                child: Row(
                  children: [
                    const BrushIcon(Icons.account_tree_outlined,
                        size: 16, color: T.accent),
                    const SizedBox(width: 8),
                    Text('任务分派', style: ui(13, weight: FontWeight.w600)),
                    const SizedBox(width: 10),
                    Text(
                      '${runs.length} 个${active > 0 ? ' · $active 进行中' : ''}',
                      style: ui(10.5, color: active > 0 ? T.accent : T.textFaint),
                    ),
                    if (state.agentRunning) ...[
                      const SizedBox(width: 10),
                      const SizedBox(
                        width: 9,
                        height: 9,
                        child: CircularProgressIndicator(
                            strokeWidth: 1.5, color: T.accent),
                      ),
                    ],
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
              if (runs.isEmpty)
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.hourglass_empty, size: 30, color: T.textFaint),
                        const SizedBox(height: 10),
                        Text('这一轮还没有分派任务',
                            style: ui(12, color: T.textDim)),
                        const SizedBox(height: 6),
                        Text('写作器 / 剧情生成器一动工，就会在这里出现',
                            style: ui(10.5, color: T.textFaint)),
                      ],
                    ),
                  ),
                )
              else
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                    itemCount: runs.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (ctx, i) => _TaskCard(
                        run: runs.toList()[i],
                        progress: _progressOf(runs.toList()[i])),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 这个任务下面挂的 sub_note（「第 1/2 段」「已润色 2811→2795 字」）。
  /// 用章号前缀归属：`ch039 · …` 的都算 `drafter@ch039`。
  List<String> _progressOf(SubAgentRun run) {
    final key = '$run.call'.replaceFirst('drafter@', '');
    final out = <String>[];
    for (final e in state.agentSteps) {
      if (e.type != 'sub_note') continue;
      final text = e.content.isEmpty ? e.preview : e.content;
      if (text.isEmpty) continue;
      final clean = text.replaceAll(RegExp(r'^\s*\d+\s*'), '');
      if (key.isNotEmpty && clean.contains(key)) {
        out.add(clean.split(key).last.trimLeft());
      } else if (run.agent == 'plotter' &&
          (clean.contains('卖点') ||
              clean.contains('曲线') ||
              clean.contains('单元'))) {
        out.add(clean);
      }
    }
    return out.length > 40 ? out.sublist(out.length - 40) : out;
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({required this.run, required this.progress});

  final SubAgentRun run;
  final List<String> progress;

  @override
  Widget build(BuildContext context) {
    final isWriter = run.agent == 'drafter';
    final isPlotter = run.agent == 'plotter';
    final good = !AppState.subStopIsError(run.stop);
    final color = run.done
        ? (good ? T.accent : T.red)
        : (isPlotter ? Colors.purple : T.textDim);
    final icon = isWriter
        ? Icons.edit_note
        : (isPlotter ? Icons.account_tree_outlined : Icons.psychology_alt_outlined);
    final label = run.name.isNotEmpty
        ? run.name
        : (isWriter ? '正文写作器' : (isPlotter ? '剧情生成器' : run.agent));

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
      decoration: BoxDecoration(
        color: T.surfaceAlt,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: T.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              BrushIcon(icon, size: 15, color: color),
              const SizedBox(width: 8),
              Flexible(
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(12, weight: FontWeight.w600)),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(run.call,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ui(10, color: T.textFaint)),
              ),
              const Spacer(),
              if (!run.done)
                Text('进行中', style: ui(10, color: T.accent))
              else
                Text(good ? '完成' : '失败',
                    style: ui(10, color: good ? T.textDim : T.red)),
            ],
          ),
          if (run.task.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
              decoration: BoxDecoration(
                color: T.surface,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                run.task.length > 420 ? '${run.task.substring(0, 420)}…' : run.task,
                style: ui(10.5, color: T.textDim, height: 1.45),
              ),
            ),
          ],
          if (progress.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              constraints: const BoxConstraints(maxHeight: 132),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final p in progress)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 3),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('· ', style: ui(10.5, color: T.textFaint)),
                            Expanded(
                              child: Text(p,
                                  style: ui(10.5,
                                      color: T.textFaint, height: 1.35)),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (run.result.isNotEmpty || run.chars > 0) ...[
            const SizedBox(height: 7),
            Text(
              '${run.chars > 0 ? '${run.chars} 字 · ' : ''}'
              '${run.result.length > 180 ? '${run.result.substring(0, 180)}…' : run.result}',
              style: ui(10.5, color: good ? T.accent : T.red),
            ),
          ],
        ],
      ),
    );
  }
}
