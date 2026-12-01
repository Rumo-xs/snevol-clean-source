import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import 'pet_brain.dart';

/// 桌宠：只负责「画」。
///
/// 情绪、动作触发、开口时机全在 [PetBrain]；这一层不做判断，
/// 所以以后换成骨骼动画或 3D，只要换掉这个文件。
class PetView extends StatefulWidget {
  const PetView({
    super.key,
    required this.brain,
    this.height = 236,
    this.onDrag,
    this.onScale,
    this.shiftX = 0,
    this.onTravel,
  });

  final PetBrain brain;
  final double height;

  /// 拖动：给的是位移增量，由外壳决定摆到哪、以及边界
  final void Function(Offset delta)? onDrag;

  /// 缩放：Ctrl + 滚轮，给的是倍率（>1 变大）
  final void Function(double factor)? onScale;

  /// 外壳目前把她放在默认位置左边多少（负 = 偏左）。
  /// 她靠这个决定下一步往哪边迈 —— 走到边上就该往回走，不能一路飘出去。
  final double shiftX;

  /// 走完一段，把**净位移**交还给外壳，由外壳改自己的摆放位置。
  /// 交接和回待机必须发生在同一帧，否则她会先弹回原位再被挪走。
  final void Function(double dx)? onTravel;

  /// flutter_test 会设 FLUTTER_TEST=true。
  /// 呼吸/眨眼/序列帧都是循环动画，会让 pumpAndSettle 永远等不到静止 ——
  /// 全量测试会挂十几条。测试里只画静帧。
  static bool get isTest => Platform.environment['FLUTTER_TEST'] == 'true';

  /// 视线 → 素材名。缺哪个方向就退到相邻方向，不会出现"没图就跳回正面"。
  static String? gazeAsset(int gx, int gy) {
    if (gx == 0 && gy == 0) return null;
    if (gy < 0) return gx < 0 ? 'assets/pet/look_ul.png' : 'assets/pet/look_up.png';
    if (gy > 0) {
      if (gx < 0) return 'assets/pet/look_dl.png';
      if (gx > 0) return 'assets/pet/look_dr.png';
      return 'assets/pet/look_d.png';
    }
    return gx < 0 ? 'assets/pet/look_l.png' : 'assets/pet/look_r.png';
  }

  // ---- 走路位移：帧只管四肢怎么摆，走多远由这条曲线算 ----
  //
  // 0 正面 / 1 侧面（朝左才有，朝右直接起步）/ 2..5 四步 / 6.. 收步站定。
  // 单程：走到就**停在那儿**，不回来 —— 净位移在结束时交给外壳持有。
  static const int _walkStepFirst = 2;
  static const int _walkStepLast = 5;

  /// 一段走多远：以显示高度为单位。0.48 × 236 ≈ 113px，差不多一个身宽。
  ///
  /// 以前是 40px 的 `sin`，两个问题叠在一起：距离太短（几乎看不出在走），
  /// 而且正弦让两端停住、中段猛冲 —— 那是"滑"不是"走"。
  /// 现在是**四步等距**，每一步都是同一个步幅。
  static const double _walkReach = 0.48;

  /// 走路位移曲线：帧序号 → 横向位移（px）。
  ///
  /// [dir] = -1 朝左 / +1 朝右。抽成纯函数是为了能直接验算：
  /// 用动画去测"每帧位移是否等距"会被测试时钟的采样对齐搞得时好时坏，
  /// 数学本身该单独钉住。
  static double walkDrift(int index, int dir, double height) {
    if (index <= 1) return 0;                        // 起步前的两帧原地
    final unit = height * _walkReach / 4;            // 四步
    final steps = (index - 1).clamp(0, 4);           // 2→1 步 … 5→4 步，之后保持
    return dir * unit * steps;
  }

  /// 一段走完的净位移（交接给外壳用）
  static double walkTravel(int dir, double height) => dir * height * _walkReach;

  // ---- 跳跃腾空：素材里没有高度，高度必须由程序给 ----
  //
  // 五张跳跃帧全部贴在 871 的脚底基线上（实测 bbox bottom 都是 871）：
  // 蹲、蹬、空中、下落只靠**姿势**区分，纵向一动不动。
  // 所以现在看到的是"在原地举手"，不是"跳"——缺的是离地那 40px。

  /// 逐帧腾空高度（× 显示高度，正数向上；负数 = 蹲下压）。
  /// 序列是 t_front / jump_01..05 / t_front —— 蹲 → 蹬 → 顶点 → 落 → 站。
  static const _jumpLift = <double>[0, -0.012, 0.075, 0.17, 0.075, 0, 0];

  static double jumpLift(int index, double height) {
    if (index < 0 || index >= _jumpLift.length) return 0;
    return _jumpLift[index] * height;
  }

  @override
  State<PetView> createState() => _PetViewState();
}

class _PetViewState extends State<PetView> with TickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4200),
  );

  /// 动作序列。0..1 推进，帧号由它算。
  late final AnimationController _seq = AnimationController(vsync: this);

  /// 整条序列走缓入缓出：匀速播放一启动就"窜"出去，收尾又"急停"，
  /// 这正是僵硬的来源。加了曲线之后起落都有重量。
  late final Animation<double> _eased =
      CurvedAnimation(parent: _seq, curve: Curves.easeInOutSine);

  Timer? _blinkTimer;
  Timer? _hoverTimer;
  Timer? _hoverDebounce;

  /// 双指缩放：记录上一帧的 scale，用比值算增量（桌面端是 Ctrl+滚轮）。
  double _lastScale = 1;
  int? _hoverX;
  int? _hoverY;
  bool _blink = false;
  int _lastSeed = 0;

  /// 这一趟走路朝哪边：-1 左 / +1 右。动作开始时定下来，中途不改。
  int _walkDir = -1;

  /// 开局把所有帧先解一遍码。
  ///
  /// `gaplessPlayback` 只保证"新图没就绪时保留旧图"，但**第一次**用到某张图
  /// 仍然会空一帧 —— 连拍里看到的"人整个消失"就是这一下。
  static const _allFrames = [
    'calm', 'happy', 'sad', 'sleepy', 'panic', 'content', 'reading', 'surprise',
    'blink_closed', 'glance',
    'look_l', 'look_r', 'look_up', 'look_d', 'look_dl', 'look_dr', 'look_ul',
    't_front', 't_3q', 't_side', 'rot135', 'rot180', 'rot225', 'side_l',
  ];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (PetView.isTest) return;
    for (final n in _allFrames) {
      precacheImage(AssetImage('assets/pet/$n.png'), context);
    }
    for (var i = 1; i <= 5; i++) {
      precacheImage(AssetImage('assets/pet/jump_0$i.png'), context);
    }
  }

  @override
  void initState() {
    super.initState();
    _lastSeed = widget.brain.actionSeed;
    widget.brain.addListener(_onBrain);
    if (!PetView.isTest) {
      _breath.repeat();
      _scheduleBlink();
    }
  }

  @override
  void dispose() {
    _blinkTimer?.cancel();
    _hoverTimer?.cancel();
    _hoverDebounce?.cancel();
    widget.brain.removeListener(_onBrain);
    _breath.dispose();
    _seq.dispose();
    super.dispose();
  }

  void _onBrain() {
    if (widget.brain.actionSeed != _lastSeed) {
      _lastSeed = widget.brain.actionSeed;
      _playAction();
    }
  }

  void _playAction() {
    final action = widget.brain.action;
    if (action == PetAction.walk) {
      // 走到边上就该往回走：她不能一路往左飘出画面。
      // 阈值取 1.4 段 —— 也就是最多连走两段（≈226px）就折返。
      final travel = widget.height * PetView._walkReach;
      _walkDir = widget.shiftX <= -travel * 1.4 ? 1 : -1;
    }
    final n = _frames().length;
    if (n == 0) return;
    _seq.duration = Duration(milliseconds: n * _msPerFrame);
    _seq.forward(from: 0).whenComplete(() {
      if (!mounted) return;
      if (widget.brain.action == PetAction.walk) {
        // 单程走完：净位移交给外壳，和"回待机"必须在同一帧生效，
        // 否则 drift 先归零 → 她弹回原位 → 下一帧才被挪走，中间闪一下。
        final landed = PetView.walkDrift(
            _frames().length - 1, _walkDir, widget.height);
        if (landed != 0) widget.onTravel?.call(landed);
      }
      widget.brain.actionFinished();
    });
  }

  /// 眨眼：3–7 秒一次，只在她站着不动且表情是 calm 时。
  /// 闭眼帧的姿势和 calm 完全一致（同一张图出的），换过去不会穿帮。
  void _scheduleBlink() {
    _blinkTimer?.cancel();
    final wait = Duration(milliseconds: 3000 + math.Random().nextInt(4000));
    _blinkTimer = Timer(wait, () {
      if (!mounted) return;
      if (widget.brain.action == PetAction.idle &&
          widget.brain.mood == PetMood.calm) {
        setState(() => _blink = true);
        Timer(const Duration(milliseconds: 110), () {
          if (mounted) setState(() => _blink = false);
        });
      }
      _scheduleBlink();
    });
  }

  /// 每个动作的节奏不一样：走路要快，转身要慢 —— 太快就是"闪一下"，看不出是转身。
  int get _msPerFrame => switch (widget.brain.action) {
        PetAction.turn => 133,  // 15 帧 × 133ms ≈ 2.0s
        PetAction.jump => 120,  // 7 帧 × 120ms ≈ 0.84s（跳本来就该利索）
        _ => 110,               // 走路：朝左 9 帧 ≈ 1.0s，朝右 6 帧 ≈ 0.66s
      };

  /// 走路序列只用线性相位。
  ///
  /// 以前整条序列套 easeInOutSine，结果首末两帧各占 17% 的时间、中间帧只有 5% ——
  /// 表现为"起步卡一下、收尾又卡一下，中间赶工"，步频根本不是匀速的。
  /// 缓动该给位移和关节，不该给帧号。转身/跳跃保留缓动（那两下本来就该有起落）。
  double get _phase =>
      widget.brain.action == PetAction.walk ? _seq.value : _eased.value;

  /// 走路是**单程**：只朝一个方向走，走到就停在那儿（净位移交给外壳）。
  ///
  /// 朝左有全套过渡帧（正面→侧面→四步→t_side→t_3q→正面），
  /// 朝右只有 walk_0N 这一组，没有朝右的过渡帧 —— 素材就是不对称的，
  /// 所以朝右走成 6 帧：正面 → 四步 → 正面。宁可短一截，也不用镜像凑
  /// （镜像会把发簪、袖口纹样翻到另一边）。
  List<String> _frames() {
    switch (widget.brain.action) {
      case PetAction.walk:
        final left = _walkDir < 0;
        return [
          'assets/pet/t_front.png',
          if (left) 'assets/pet/side_l.png',
          for (var i = 1; i <= 4; i++)
            left ? 'assets/pet/walk_l0$i.png' : 'assets/pet/walk_0$i.png',
          if (left) ...['assets/pet/t_side.png', 'assets/pet/t_3q.png'],
          'assets/pet/t_front.png',
        ];
      case PetAction.turn:
        // 朝左拧到底再拧回来。正面这一段（最常被看到的）现在有 5 个中间角度，
        // 不再是正面直接跳侧面。背面只经过一次，因为背对的时候看不出细节。
        return [
          'assets/pet/t_front.png',
          'assets/pet/f60.png',
          'assets/pet/f45.png',
          'assets/pet/f30.png',
          'assets/pet/f15.png',
          'assets/pet/side_l.png',
          'assets/pet/rot225.png',
          'assets/pet/rot180.png',
          'assets/pet/rot225.png',
          'assets/pet/side_l.png',
          'assets/pet/f15.png',
          'assets/pet/f30.png',
          'assets/pet/f45.png',
          'assets/pet/f60.png',
          'assets/pet/t_front.png',
        ];
      case PetAction.jump:
        // 起止都用正面，跟待机同朝向 —— 这样也能硬切，不需要交叉淡入。
        // 中间五帧是侧视，跳的过程本来就该侧着看。
        return [
          'assets/pet/t_front.png',
          for (var i = 1; i <= 5; i++) 'assets/pet/jump_0$i.png',
          'assets/pet/t_front.png',
        ];
      case PetAction.idle:
        return const [];
    }
  }

  int get _index {
    final n = _frames().length;
    if (n == 0) return 0;
    return (_phase * n).floor().clamp(0, n - 1);
  }

  /// 帧对位表：把每帧的**躯干中线**拉回同一列（源图 480×900 像素空间的修正量）。
  ///
  /// 这批动作帧是逐帧单独出的，人物在画布里的横向位置本来就不齐：
  /// 走路帧实测 head_cx 从 176 到 279，整套循环里她"横着漂"了 90.7px
  /// （缩到 236 高就是 23.8px）。硬切播放时，眼睛看到的不是腿在摆，
  /// 而是**整个人在原地左右抖** —— 这就是闪烁的主因。
  ///
  /// 表里的值 = 目标列 − 该帧的锚点。走路帧用头部中线（248 = calm.png 的 248.3）；
  /// 跳跃帧不能用头 —— 她起跳时头会仰、蹲下时头会低，头中线从 218 漂到 282，
  /// 按头对齐等于让整条身体跟着仰俯甩动，所以跳跃帧改用躯干中线（目标 250）。
  /// 位移仍然完全交给 [_drift] / [_lift]：帧只管四肢，走多远跳多高由程序算。
  static const _frameFix = <String, double>{
    // 朝左走的四帧（她先往左走出去）
    'walk_l01': 57.5, 'walk_l02': 72.0, 'walk_l03': 16.1, 'walk_l04': 30.0,
    'walk_l05': 45.4, 'walk_l06': 53.8, 'walk_l07': 31.8, 'walk_l08': 38.0,
    // 朝右走的四帧
    'walk_01': -7.3, 'walk_02': -18.0, 'walk_03': -18.7, 'walk_04': -11.0,
    'walk_05': -9.1, 'walk_06': -21.9, 'walk_07': -19.4, 'walk_08': -31.0,
    // 首尾过渡帧，跟走路帧同一套坐标
    't_front': 0.5, 'side_l': -4.7, 'rot180': 8.7, 't_side': -7.9, 't_3q': -5.5,
    // 注意：转身的中间角度（f60/f45/f30/f15/rot225）**不进表**。
    // 量过：这批帧的 bbox 中心恒定在 239.0–239.5，原地旋转本来就对齐好了；
    // 按头中线去修反而会造出 1.3–3.9px 的假横滑（头在转身时本来就该扫过去）。
    // 同理，走路帧的 bbox 中心也是恒定的 —— 那条"漂移"全在头与身体之间，
    // 所以走路只能按头对齐：头是视觉焦点，也是行进中最该稳住的点。
    // 跳跃五帧，按躯干中线对齐到 250（jump_01 会裁掉 4px 裙角，屏幕上是 1px）
    'jump_01': -32.0, 'jump_02': 12.0, 'jump_03': 18.0, 'jump_04': 19.0,
    'jump_05': 32.0,
  };

  /// 当前帧的对位修正，源像素 → 显示像素
  double get _frameShift {
    final f = _frameFix[_asset];
    if (f == null) return 0;
    return f * widget.height / 900;
  }

  String get _asset {
    final b = widget.brain;
    if (b.action == PetAction.idle) {
      if (_blink && b.mood == PetMood.calm) return 'assets/pet/blink_closed.png';
      // 只有 calm / glance 这两种站姿有对应的 look_* 素材；
      // 别的表情本身就是姿态语言（委屈已经低头了），不再叠加
      if (b.mood == PetMood.calm || b.mood == PetMood.glance) {
        final g = PetView.gazeAsset(_hoverX ?? b.gazeX, _hoverY ?? b.gazeY);
        if (g != null) return g;
      }
      return b.mood.asset;
    }
    final frames = _frames();
    return frames[_index];
  }

  double get _drift => widget.brain.action == PetAction.walk
      ? PetView.walkDrift(_index, _walkDir, widget.height)
      : 0;

  /// 腾空高度（px，正数向上）；只有跳跃序列有
  double get _lift => widget.brain.action == PetAction.jump
      ? PetView.jumpLift(_index, widget.height)
      : 0;

  /// 现在左右都有各自的素材，不再需要镜像
  double get _flipX => 1;

  /// 在当前走路段（四步）里的位置（0..1）；不在这一步段就返回 -1
  double get _walkPhase {
    final i = _index;
    if (i < PetView._walkStepFirst || i > PetView._walkStepLast) return -1;
    return (i - PetView._walkStepFirst) /
        (PetView._walkStepLast - PetView._walkStepFirst);
  }

  /// 一个循环两步，所以起伏是 2 次；落地时最低、过渡帧最高
  double get _stepBob {
    final p = _walkPhase;
    if (p < 0) return 0;
    return -2.2 * math.sin(p * math.pi * 2).abs() + 1.1;
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.height * 480 / 900;
    return AnimatedBuilder(
      animation: Listenable.merge([_breath, _seq, widget.brain]),
      builder: (context, _) {
        final t = _breath.value * 2 * math.pi;
        // 呼吸不是匀速正弦：吸气快、呼气慢
        final s = math.sin(t + 0.35 * math.sin(t));

        final walking = widget.brain.action == PetAction.walk;
        final drift = _drift;
        final fix = _frameShift;
        final flipX = _flipX;
        // 走路的"重量"靠身体给，不靠加帧：
        // 起伏必须和步频对齐 —— 四步是两步的循环，所以这一段里颠两下。
        // 之前写的是 sin(seq*8π)，和实际步点对不上，看着像在抖。
        final stepBob = walking ? _stepBob : 0.0;
        // 走路时两件事要关掉，它们都是"整图逐帧重采样"的抖动源：
        //   1) 前倾 rotation：转 1° 就换一次采样相位，边缘细碎地闪，看着像画质差；
        //   2) 呼吸的纵向缩放：一步里两次起伏和步点打架。
        // 走路的重量全部交给 stepBob，起落是干净的。
        final dy = (walking ? 0.0 : -1.6 * s) + stepBob - _lift;
        final sy = walking ? 1.0 : 1 + 0.008 * s;
        // 腾空比例：影子要随之变小变淡，否则她在半空、影子还是实心一块
        final air = (_lift / widget.height).clamp(0.0, 0.3);

        return SizedBox(
          width: w,
          height: widget.height + 34,
          child: Column(
            // 必须 min：max 会在宽松约束下撑满高度，
            // mainAxisAlignment.end 会把内容推到容器外
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              // 气泡跟着她走：她走到左边还在原地说话，看着像两个东西
              Transform.translate(
                offset: Offset(drift + fix, 0),
                child: _bubble(),
              ),
              Listener(
                // Ctrl + 滚轮缩放。不用普通滚轮：她在编辑器上，滚轮要留给正文
                onPointerSignal: (e) {
                  if (e is PointerScrollEvent &&
                      HardwareKeyboard.instance.isControlPressed) {
                    widget.onScale?.call(
                        e.scrollDelta.dy > 0 ? 0.92 : 1.08);
                  }
                },
                child: GestureDetector(
                onTap: widget.brain.tap,
                // 一根手指：拖着她走；两根手指：捏合改大小。
                // 手机上没有 Ctrl+滚轮，缩放只能靠捏。
                onScaleStart: (_) => _lastScale = 1,
                onScaleUpdate: (d) {
                  if (d.pointerCount >= 2) {
                    final f = d.scale / _lastScale;
                    _lastScale = d.scale;
                    if ((f - 1).abs() > 0.002) widget.onScale?.call(f);
                  } else {
                    widget.onDrag?.call(d.focalPointDelta);
                  }
                },
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  onHover: (e) {
                    // 鼠标在她身上时她盯着鼠标：两轴各取符号，中间留一点死区
                    final w = widget.height * 480 / 900;
                    final dx = e.localPosition.dx - w / 2;
                    final dy = e.localPosition.dy - widget.height * 0.18;
                    final gx = dx.abs() < 6 ? 0 : (dx < 0 ? -1 : 1);
                    final gy = dy.abs() < 10 ? 0 : (dy < 0 ? -1 : 1);
                    // 防抖：鼠标在交界处抖动时会反复触发，稳定 90ms 才真正切换
                    _hoverDebounce?.cancel();
                    _hoverDebounce = Timer(
                      const Duration(milliseconds: 90),
                      () {
                        if (mounted && (gx != _hoverX || gy != _hoverY)) {
                          setState(() {
                            _hoverX = gx;
                            _hoverY = gy;
                          });
                        }
                      },
                    );
                    _hoverTimer?.cancel();
                    _hoverTimer = Timer(const Duration(milliseconds: 1400), () {
                      if (mounted) {
                        setState(() {
                          _hoverX = null;
                          _hoverY = null;
                        });
                      }
                    });
                  },
                  child: SizedBox(
                    width: w,
                    height: widget.height,
                    child: Stack(
                      alignment: Alignment.bottomCenter,
                      // 走路要真的走出这个框：位移是程序给的（113px > 半个身宽），
                      // 默认 hardEdge 会把她走到一半就裁掉 —— 那正是"跑不远"的一半原因。
                      clipBehavior: Clip.none,
                      children: [
                        // 脚下的墨晕：没有影子就是贴纸
                        Positioned(
                          // 素材 900 高、脚底在 872 行，底部有 28px 空白；
                          // 影子要贴脚底线，不能贴画布底（否则人像浮在空中）
                          bottom: widget.height * (900 - 872) / 900 - 3,
                          child: Transform.translate(
                            // 影子跟着脚走：对位修正也算位移的一部分，否则影子和脚会错开
                            offset: Offset(drift + fix, 0),
                            child: Container(
                              width: w * 0.52 * (1 - 1.2 * air),
                              height: 9,
                              decoration: BoxDecoration(
                                color: const Color(0xFF2A2723).withValues(
                                    alpha: (walking ? 0.07 : 0.10) *
                                        (1 - 1.4 * air)),
                                borderRadius: BorderRadius.circular(50),
                              ),
                            ),
                          ),
                        ),
                        Transform.translate(
                          // 一段位移 = 程序算的 drift（走出去再回来）
                          //          + 帧对位修正 fix（把每帧的头摆回同一列）
                          offset: Offset(drift + fix + _gazeLean.dx,
                              dy + _gazeLean.dy),
                          child: Transform.scale(
                            scaleY: sy,
                            alignment: Alignment.bottomCenter,
                            child: Transform.scale(
                              scaleX: flipX,
                              alignment: Alignment.bottomCenter,
                              child: _sprite(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 底图 + 一层"位移的头"。
  ///
  /// 头那一层用 ShaderMask 在底部做渐变羽化：不加羽化，平移后脖子会露出
  /// 一条硬边；加了之后看起来就是"她微微偏了偏头"。
  /// 一帧渲染：底图 + 位移的头。
  ///
  /// 头那一层用 ShaderMask 在底部做渐变羽化，否则平移后脖子会露出硬边。
  /// 视线方向带来的整体重心偏移。
  /// 换素材只解决"看哪儿"，加这一点点位移才有"她朝你偏了一下"的重量感；
  /// 幅度必须很小（1.5px），大了就变成整个人在滑。
  Offset get _gazeLean {
    final gx = _hoverX ?? widget.brain.gazeX;
    final gy = _hoverY ?? widget.brain.gazeY;
    return Offset(gx * 1.5, gy * 1.0);
  }

  /// 单帧渲染。视线不再靠"平移头"，而是整帧换成 look_* 素材 ——
  /// 平移会把头发和肩膀的连接处错开，看起来像头被拎走了。
  Widget _layer(String asset) {
    return Image.asset(
      asset,
      key: ValueKey(asset),
      height: widget.height,
      filterQuality: FilterQuality.medium,
      gaplessPlayback: true,
    );
  }

  Widget _sprite() {
    final acting = widget.brain.action != PetAction.idle;
    if (!acting) return _layer(_asset);
    // 所有动作都是单层硬切。
    // 交叉淡入在两张**不同姿势**之间只有重叠处不透明，观感是发虚 + 闪烁；
    // 双层的写法还会在轮廓差处露出上一张（"人停在原地"）。硬切才是对的。
    return _layer(_asset);
  }

  Widget _bubble() {
    final text = widget.brain.bubble;
    return SizedBox(
      height: 30,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 260),
        opacity: text.isEmpty ? 0 : 1,
        child: text.isEmpty
            ? const SizedBox.shrink()
            : Container(
                constraints: const BoxConstraints(maxWidth: 190),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: T.surface,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: T.inkLineFaint),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF2A2723).withValues(alpha: 0.06),
                      blurRadius: 8,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Text(text, style: ui(10.5, color: T.textDim, height: 1.4)),
              ),
      ),
    );
  }
}
