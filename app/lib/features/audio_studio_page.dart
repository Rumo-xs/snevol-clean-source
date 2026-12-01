/// 配音台：按"人做有声书"的顺序排的三个阶段。
///
/// 旧版是一个「配音」按钮直接开跑：人还没听过一句、没定过角色，整章已经合成完了，
/// 钱花了才发现旁白声音不对 —— 顺序是反的。
///
/// 这里改成导演流程：
///   ① 定声音   听每个角色一句，不满意就换（不花整章的钱）
///   ② 开跑     明确告诉他"要合多少段、多少钱的东西"，确认后才跑
///   ③ 听审     从头连着听，听到问题就地改：换音色 / 改读音 / 只重配这句
///   ④ 导出
///
/// 三个阶段共享同一页，是为了让"回去改声音"只要点一下步骤条，
/// 而不是退出对话框、找入口、再进来。
library;

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/audio_state.dart';
import '../core/theme.dart';
import '../widgets/panel_widgets.dart';
import 'audio_cast_step.dart';
import 'audio_review_step.dart';

enum AudioStage { cast, run, review }

Future<void> openAudioStudio(BuildContext context, AppState state) async {
  await state.audio.refresh();
  state.setAudioTab(true);
}

/// 嵌在写作台里的配音面板（正文页签旁边那个）。
///
/// 不再是自己一页：写作台的章节栏、书签、工具栏都还在，
/// 人始终知道"我在改哪本书的哪一章"。
class AudioStudioPanel extends StatefulWidget {
  const AudioStudioPanel({super.key, required this.state});

  final AppState state;

  @override
  State<AudioStudioPanel> createState() => _AudioStudioPanelState();
}

class _AudioStudioPanelState extends State<AudioStudioPanel> {
  late AudioStage _stage;
  Set<int> _stale = const {};
  bool _autoJumped = false;

  AppState get state => widget.state;
  AudioState get a => state.audio;

  @override
  void initState() {
    super.initState();
    // 已经有音频就直接进听审；没配过声音就先定声音
    _stage = a.hasAudio ? AudioStage.review : AudioStage.cast;
    // 页签切换不走 openAudioStudio，没人替我们拉状态 ——
    // 不 refresh 的话 total 恒为 0，底栏一直停在"正在解析这一章…"。
    a.refresh();
    _loadStale();
  }

  Future<void> _loadStale() async {
    final s = await a.staleIndexes();
    if (!mounted) return;
    setState(() => _stale = s);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: a,
      builder: (context, _) {
        _maybeJump();
        return Container(
          color: T.bg,
          child: Column(
            children: [
              _topBar(),
              const Divider(height: 1, color: T.border),
              // 阅读型页面必须有"版心"：整页铺满 1600 宽时，
              // 段落左端和右侧操作隔着一整个屏幕，眼睛要横跳。
              Expanded(child: Center(child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: _body(),
              ))),
              const Divider(height: 1, color: T.border),
              _bottomBar(),
            ],
          ),
        );
      },
    );
  }

  /// 合成跑完自动进听审，不让用户对着"100%"发呆不知道下一步。
  void _maybeJump() {
    if (_stage != AudioStage.run) return;
    if (!a.running && a.done > 0 && !_autoJumped) {
      _autoJumped = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _stage = AudioStage.review);
        _loadStale();
      });
    }
  }

  Widget _topBar() {
    return Container(
      height: 42,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      color: T.surface,
      child: Row(
        children: [
          _steps(),
          const Spacer(),
          Text(
            a.total > 0 ? '${a.total} 段 · ${a.chars} 字' : '',
            style: number(9.5, color: T.textFaint, weight: FontWeight.w500),
          ),
        ],
      ),
    );
  }

  Widget _steps() {
    const labels = ['定声音', '开跑', '听审'];
    final current = _stage.index;
    return Row(
      children: [
        for (var i = 0; i < labels.length; i++) ...[
          GestureDetector(
            onTap: () {
              // 只允许回到已经过的阶段：没合成时点"听审"没有意义
              if (i <= current || (i == AudioStage.review.index && a.hasAudio)) {
                setState(() => _stage = AudioStage.values[i]);
              }
            },
            child: Row(
              children: [
                Container(
                  width: 18,
                  height: 18,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i == current
                        ? T.accent
                        : (i < current ? T.accent.withValues(alpha: 0.16) : T.inkSoft),
                  ),
                  child: Text('${i + 1}',
                      style: number(9,
                          color: i == current
                              ? T.onAccent
                              : (i < current ? T.accent : T.textFaint),
                          weight: FontWeight.w600)),
                ),
                const SizedBox(width: 5),
                Text(labels[i],
                    style: ui(11,
                        color: i == current ? T.text : T.textFaint,
                        weight: i == current ? FontWeight.w600 : FontWeight.w400)),
              ],
            ),
          ),
          if (i != labels.length - 1)
            Container(
              width: 22,
              height: 1,
              margin: const EdgeInsets.symmetric(horizontal: 7),
              color: i < current ? T.accent.withValues(alpha: 0.4) : T.inkLine,
            ),
        ],
      ],
    );
  }

  Widget _body() {
    switch (_stage) {
      case AudioStage.cast:
        return AudioCastStep(state: state, onStart: _start);
      case AudioStage.run:
        return _runView();
      case AudioStage.review:
        return AudioReviewStep(state: state, stale: _stale, onRecheck: _loadStale);
    }
  }

  Widget _runView() {
    final prog = a.progress;
    final total = a.total;
    final done = a.done;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('正在合成', style: ui(15, weight: FontWeight.w600)),
            const SizedBox(height: 18),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: total > 0 ? done / total : null,
                minHeight: 6,
                backgroundColor: T.border,
                color: T.accent,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              total > 0 ? '$done / $total 段' : '准备中…',
              style: number(12, color: T.textDim),
            ),
            const SizedBox(height: 6),
            Text(
              '${prog['speaker'] ?? ''}'.isEmpty
                  ? '可以关掉这一页，合成会在后台继续'
                  : '正在处理：${prog['speaker']}',
              style: ui(10.5, color: T.textFaint),
            ),
            const SizedBox(height: 24),
            PanelButton(
              label: '放到后台，先不管',
              icon: Icons.south_east,
              plainIcon: true,
              onTap: () => Navigator.of(context).maybePop(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar() {
    return Container(
      height: 60,
      color: T.surface,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 860),
          child: Row(
        children: [
          if (_stale.isNotEmpty && _stage == AudioStage.review)
            Expanded(
              child: Row(
                children: [
                  const Icon(Icons.info_outline, size: 15, color: T.accent),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      '正文改过，${_stale.length} 段与音频对不上',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ui(11, color: T.accent),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => _start(onlyStale: true),
                    child: Text('只重配这些', style: ui(11, color: T.accent)),
                  ),
                ],
              ),
            )
          else
            const Spacer(),
          if (_stage == AudioStage.cast) ...[
            // 点之前先让他知道这一步要花多少：整章不是免费的
            Expanded(
              child: Text(
                a.total > 0
                    ? '这一章 ${a.total} 段 · ${a.chars} 字'
                        '${a.done > 0 ? ' · 已合 ${a.done} 段' : ''}'
                    : '正在解析这一章…',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ui(10.5, color: T.textFaint),
              ),
            ),
            PanelButton(
              label: '重新分配（按性别）',
              icon: Icons.shuffle,
              emphasis: PanelEmphasis.ghost,
              onTap: () => a.autoAssignCast(),
            ),
            const SizedBox(width: 8),
            PanelButton(
              label: _startLabel(),
              icon: Icons.play_arrow_rounded,
              primary: true,
              plainIcon: true,
              onTap: () => _start(),
            ),
          ],
          if (_stage == AudioStage.review) ...[
            PanelButton(
              label: '导出本章',
              icon: Icons.file_download_outlined,
              emphasis: PanelEmphasis.ghost,
              plainIcon: true,
              onTap: () => _export(),
            ),
            const SizedBox(width: 8),
            PanelButton(
              label: '重新开跑',
              icon: Icons.refresh,
              plainIcon: true,
              onTap: () => _start(force: true),
            ),
          ],
        ],
          ),
        ),
      ),
    );
  }

  String _startLabel() {
    final missing = a.total - a.done;
    if (a.done > 0 && missing > 0) return '继续（还差 $missing 段）';
    if (a.done > 0) return '已经合过了，去听审';
    return '开始合一章';
  }

  Future<void> _start({bool force = false, bool onlyStale = false}) async {
    if (!force && !onlyStale && a.hasAudio && a.done >= a.total && a.total > 0) {
      setState(() => _stage = AudioStage.review);
      return;
    }
    _autoJumped = false;
    setState(() => _stage = AudioStage.run);
    await a.synthesize(force: force);
  }

  Future<void> _export() async {
    final r = await a.exportChapter();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(r.ok ? '已导出：${r.message}' : r.message, style: ui(11))),
    );
  }
}
