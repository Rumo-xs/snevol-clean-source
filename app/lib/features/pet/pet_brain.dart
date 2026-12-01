import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/app_state.dart';

/// 桌宠的情绪。每个值对应 `assets/pet/{name}.png` 一帧。
enum PetMood { calm, happy, sad, sleepy, panic, content, reading, surprise, glance }

/// 视线：两轴，各取 -1 / 0 / 1。
/// 用两轴而不是枚举，是因为鼠标会在八个方向上拖，枚举会长到没收边。
/// 缺素材的方向由 resolveGaze 退到相邻方向。

/// 她会做的动作。表情是「状态」，动作是「事件」——两回事。
enum PetAction { idle, walk, turn, jump }

/// 组合动作：把现成的三条序列（走/转/跳）按顺序拼起来，不额外画图。
/// 名字是给 LLM 用的稳定标识，别改。
enum PetRoutine {
  /// 走过去，转过身看你
  walkOver('walk_over', [PetAction.walk, PetAction.turn]),

  /// 来回踱两步
  pace('pace', [PetAction.walk, PetAction.walk]),

  /// 转个圈再蹦一下
  spinHop('spin_hop', [PetAction.turn, PetAction.jump]),

  /// 左右张望
  peek('peek', [PetAction.turn, PetAction.turn]),

  /// 蹦一下再转身
  greet('greet', [PetAction.jump, PetAction.turn]),

  /// 原地开心一下
  cheer('cheer', [PetAction.jump]);

  const PetRoutine(this.id, this.steps);

  final String id;
  final List<PetAction> steps;

  static PetRoutine? byId(String id) {
    for (final r in values) {
      if (r.id == id) return r;
    }
    return null;
  }
}

extension PetMoodAsset on PetMood {
  String get asset => 'assets/pet/$name.png';

  /// 表情本身也决定了要不要说话、说什么调子
  bool get wantsSpeech =>
      this == PetMood.happy ||
      this == PetMood.sad ||
      this == PetMood.content ||
      this == PetMood.surprise;
}

/// <NICKNAME>的情绪大脑。
///
/// 它不自己造情绪，只做三件事：
///   1. **评价**：盯 AppState 的变化，判断"刚才发生了什么"（写完了一章 / 出错 / 长时间没动）；
///   2. **衰减**：强情绪只维持几秒就落回基线，否则会一直挂着一张苦脸；
///   3. **克制**：什么时候能开口，由 speakGate 统管 —— 这条比情绪模型本身更决定她烦不烦。
class PetBrain extends ChangeNotifier {
  PetBrain(this.state, {DateTime Function()? clock})
      : _now = clock ?? DateTime.now {
    _lastEvent = _now();
    _lastAction = _now();
    state.addListener(_onStateChanged);
    // 测试环境里不起心跳：它每 400ms 触发一次重建，
    // pumpAndSettle 会永远等不到"没有待处理帧"。情绪测试自己驱动时钟。
    if (Platform.environment['FLUTTER_TEST'] != 'true') {
      _ticker = Timer.periodic(const Duration(milliseconds: 400), (_) => _tick());
    }
  }

  final AppState state;
  final DateTime Function() _now;

  // ---- 对外状态 ----
  PetMood mood = PetMood.calm;
  String bubble = '';
  bool get bubbleVisible => bubble.isNotEmpty;

  /// 长期关系：0–100。只用来改语气，不改表情。
  int affinity = 40;

  /// 组合动作的待播队列。一个动作播完就弹下一个。
  final List<PetAction> _queue = [];

  /// 上一次通过 pet_act 有意说出的时间。15 秒内不让摘句覆盖。
  DateTime? _routineSpokeAt;

  /// 当前动作 + 触发序号。序号每次 +1，渲染层据此判断"要不要重头播"。
  PetAction action = PetAction.idle;
  int actionSeed = 0;

  /// 视线（-1 左 / 0 正 / 1 右）与俯仰（-1 上 / 0 平 / 1 下）。
  /// 默认看人；agent 在跑时看向右边面板，看稿时低头。
  int gazeX = 0;
  int gazeY = 0;

  // ---- 内部 ----
  Timer? _ticker;
  late DateTime _lastEvent;
  DateTime _lastSpeech = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastTyping = DateTime.fromMillisecondsSinceEpoch(0);

  /// 强情绪（开心/委屈/慌张）的到期时间；到期落回基线
  DateTime? _moodUntil;
  late DateTime _lastAction;
  final _rng = Random();

  // 变化检测用
  bool _wasRunning = false;
  String _lastResult = '';
  String _lastError = '';
  String _lastStopped = '';
  int _lastTextLen = 0;
  EngineStatus _lastStatus = EngineStatus.connecting;

  @override
  void dispose() {
    _ticker?.cancel();
    state.removeListener(_onStateChanged);
    super.dispose();
  }

  // ---------------------------------------------------------------- 评价

  void _onStateChanged() {
    final now = _now();
    final textLen = state.editor.text.length;

    // 打字：手在动，说明在写 —— 她该安静看着
    if (textLen != _lastTextLen) {
      _lastTextLen = textLen;
      _lastTyping = now;
      _lastEvent = now;
      if (!state.agentRunning && mood != PetMood.panic) {
        _setMood(PetMood.reading, hold: const Duration(seconds: 6));
      }
    }

    // agent 开始跑 → 一起看稿
    if (state.agentRunning && !_wasRunning) {
      _lastEvent = now;
      _setMood(PetMood.reading, hold: Duration.zero);
    }

    // 一轮答完：这里**什么都不做**。
    // 情绪和亲密度都由引擎的 character 事件推进（applyCharacter）——
    // 客户端再算一遍就是双重计数，而且会和引擎的结论打架。
    // 只记一下"有新结果了"，用于空转检测。
    final result = state.agentResult;
    if (!state.agentRunning && result.isNotEmpty && result != _lastResult) {
      _lastResult = result;
      _lastEvent = now;
    }

    // 报错 → 她要先慌一下
    final err = state.agentError ?? '';
    if (err.isNotEmpty && err != _lastError) {
      _lastError = err;
      _lastEvent = now;
      affinity = max(0, affinity - 2);
      _setMood(PetMood.panic, hold: const Duration(seconds: 6));
      _maybeSpeak(now);
    }

    // 用户主动中断 → 她以为是自己没做好，委屈一下
    final stopped = state.agentStopped;
    if (stopped.isNotEmpty && stopped != _lastStopped) {
      _lastStopped = stopped;
      _lastEvent = now;
      _setMood(PetMood.sad, hold: const Duration(seconds: 8));
      _maybeSpeak(now);
    }

    // 引擎掉线
    if (state.status != _lastStatus) {
      _lastStatus = state.status;
      if (state.status == EngineStatus.offline) {
        _setMood(PetMood.panic, hold: const Duration(minutes: 5));
      } else if (state.status == EngineStatus.ready) {
        _setMood(PetMood.glance, hold: const Duration(seconds: 4));
      }
      _lastEvent = now;
    }

    _wasRunning = state.agentRunning;
  }

  /// 测试用：测试环境不起心跳，需要手动推一拍
  @visibleForTesting
  void tickNow() => _tick();

  // ---------------------------------------------------------------- 衰减

  void _tick() {
    final now = _now();
    final idle = now.difference(_lastEvent);

    // 强情绪到期 → 落回基线；基线随"多久没动"漂移
    if (_moodUntil != null && now.isAfter(_moodUntil!)) {
      _moodUntil = null;
      _setMood(_baselineMood(idle), hold: Duration.zero);
    }

    if (_moodUntil == null) {
      final base = _baselineMood(idle);
      if (base != mood) _setMood(base, hold: Duration.zero);
    }

    // 气泡到点自己消失
    if (bubble.isNotEmpty && now.difference(_lastSpeech).inSeconds >= 5) {
      bubble = '';
      notifyListeners();
    }

    // 长时间安静时，偶尔主动搭一句话（仍受 speechGate 约束）
    if (_moodUntil == null) _maybeSpeak(now);

    // 她有自己的生活：安静一阵就自己走两步，不是一直钉在那儿
    if (action == PetAction.idle && _moodUntil == null) {
      final since = now.difference(_lastAction);
      if (mood != PetMood.panic && since.inSeconds > 24 + _rng.nextInt(18)) {
        trigger(PetAction.walk);
      }
    }
  }

  PetMood _baselineMood(Duration idle) {
    if (state.status == EngineStatus.offline) return PetMood.panic;
    if (state.agentRunning) return PetMood.reading;

    if (idle.inMinutes >= 6) return PetMood.sleepy;
    if (idle.inMinutes >= 2) return PetMood.glance;
    return PetMood.calm;
  }

  void _setMood(PetMood m, {required Duration hold}) {
    if (hold > Duration.zero) {
      _moodUntil = _now().add(hold);
    }
    // 视线：看稿时低头看纸，agent 在跑时看向右侧面板，其余时间看人
    final wantGx = state.agentRunning ? 1 : 0;
    final wantGy = m == PetMood.reading ? 1 : 0;
    if (gazeX != wantGx || gazeY != wantGy) {
      gazeX = wantGx;
      gazeY = wantGy;
    }

    if (mood == m) {
      notifyListeners();
      return;
    }
    mood = m;
    notifyListeners();
  }

  // ---------------------------------------------------------------- 说话

  /// 开口的闸门。宁可少说，也不要变成噪音。
  bool _canSpeak(DateTime now) {
    if (state.agentRunning) return false;                       // 别打断
    if (now.difference(_lastTyping).inSeconds < 20) return false; // 正在写
    if (now.difference(_lastSpeech).inSeconds < 90) return false; // 刚说过
    return true;
  }

  void _maybeSpeak(DateTime now) {
    if (bubble.isNotEmpty) return;
    if (!mood.wantsSpeech && mood != PetMood.glance) return;
    if (!_canSpeak(now)) return;

    final pool = _lines[mood];
    if (pool == null || pool.isEmpty) return;
    bubble = pool[Random().nextInt(pool.length)];
    _lastSpeech = now;
    notifyListeners();
  }

  /// 触发一个动作。渲染层看到 seed 变了就重头播一遍。
  void trigger(PetAction a) {
    action = a;
    actionSeed++;
    _lastAction = _now();
    notifyListeners();
  }

  /// 动作播完由渲染层回调：队列里还有就接下一个，没有才回待机
  void actionFinished() {
    if (_queue.isNotEmpty) {
      trigger(_queue.removeAt(0));
      return;
    }
    if (action == PetAction.idle) return;
    action = PetAction.idle;
    notifyListeners();
  }

  /// 引擎推过来的她的状态。这才是权威来源。
  ///
  /// 以前这里是"回复超过 400 字就当她满足"——把人格建在 UI 副作用上，
  /// 阈值一改人就变了。现在引擎知道自己干了什么，只把结论送过来。
  void applyCharacter(String moodName, String line, int aff) {
    final m = _moodFromName(moodName);
    if (aff > 0 && aff != affinity) affinity = aff;

    // 她特意说的那句（pet_act 带的）15 秒内优先，不被引擎摘句覆盖
    final pinned = _routineSpokeAt;
    final pinnedNow = pinned != null && _now().difference(pinned).inSeconds < 15;
    if (line.trim().isNotEmpty && !pinnedNow) {
      bubble = line.trim();
      _lastSpeech = _now();
    }

    if (m != null) _setMood(m, hold: const Duration(seconds: 6));
    // 干完活跳一下：内容状态 + 闲着才跳，随手答一句不跳
    if (m == PetMood.content && action == PetAction.idle) {
      trigger(PetAction.jump);
    }
    notifyListeners();
  }

  static PetMood? _moodFromName(String name) {
    for (final m in PetMood.values) {
      if (m.name == name) return m;
    }
    return null;
  }

  /// 播一个组合动作。台词给了就一并说出来。
  ///
  /// 这是给 LLM 调用的入口：想让她"走过来看看你"，调一次 walk_over 就行，
  /// 不用逐条下指令。
  bool playRoutine(String id, {String text = ''}) {
    // 引擎允许一次给多个动作（`walk_over,cheer`），这里拆开依次排进队列，
    // 她会连着做完 —— 这是"动作控制能力"最直接的一层。
    final ids = id.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty);
    final steps = <PetAction>[];
    for (final one in ids) {
      final r = PetRoutine.byId(one);
      if (r == null) continue;
      steps.addAll(r.steps);
    }

    if (steps.isEmpty) {
      // 只说话：没有动作也是合法的一次"她要开口"
      if (text.trim().isEmpty) return false;
      bubble = text.trim();
      _lastSpeech = _now();
      _routineSpokeAt = _now();
      notifyListeners();
      return true;
    }

    _queue
      ..clear()
      ..addAll(steps);
    if (text.trim().isNotEmpty) {
      bubble = text.trim();
      _lastSpeech = _now();
      _routineSpokeAt = _now();
    }
    trigger(_queue.removeAt(0));
    return true;
  }

  /// 用户点了她一下：给个即时反应，不受闸门限制（这是用户主动的）
  void tap() {
    final now = _now();
    _lastEvent = now;
    _setMood(
      mood == PetMood.sad ? PetMood.glance : PetMood.happy,
      hold: const Duration(seconds: 3),
    );
    bubble = _tapLines[_rng.nextInt(_tapLines.length)];
    _lastSpeech = now;
    trigger(PetAction.turn);
    notifyListeners();
  }

  // ---------------------------------------------------------------- 台词

  /// 模板池先跑满：零成本、零延迟、可控。
  /// 关键节点接小模型是下一步，别一上来就让每句话都走 LLM。
  static const _lines = <PetMood, List<String>>{
    PetMood.happy: ['这段写顺了。', '嗯，有点意思。', '我在旁边看着呢。'],
    PetMood.sad: ['……我不吵你。', '写不下去就先歇会儿。', '这章确实难。'],
    PetMood.content: ['收工了这一章。', '今天写得不少。', '剩下的明天再说。'],
    PetMood.surprise: ['哦？', '这里转得不错。'],
    PetMood.glance: ['要不要喝口水。', '窗外天黑透了。', '…还在写吗。'],
  };

  static const _tapLines = ['嗯？', '在呢。', '别戳我。', '写你的。'];
}
