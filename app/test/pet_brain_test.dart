import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/app_state.dart';
import 'package:snevol/core/engine_client.dart';
import 'package:snevol/features/pet/pet_brain.dart';

/// 桌宠的大脑：给什么刺激，出什么情绪；什么时候该闭嘴。
/// 时钟是注入的 —— 情绪衰减全靠时间，用真实时钟测不了。
class _Clock {
  DateTime t = DateTime(2026, 10, 29, 20);
  DateTime call() => t;
  void advance(Duration d) => t = t.add(d);
}

class _Stub extends EngineClient {
  _Stub() : super(baseUrl: 'http://127.0.0.1:1', token: 't');
}

void main() {
  late AppState state;
  late _Clock clock;
  late PetBrain brain;

  setUp(() {
    state = AppState(client: _Stub());
    clock = _Clock();
    brain = PetBrain(state, clock: clock.call);
  });

  tearDown(() {
    brain.dispose();
    state.dispose();
  });

  test('默认是平静', () {
    expect(brain.mood, PetMood.calm);
  });

  test('agent 开跑 → 看稿', () {
    state.agentRunning = true;
    state.notifyListeners();
    expect(brain.mood, PetMood.reading);
  });

  test('引擎没说话时，她不会凭回复长度自己编情绪', () {
    // 以前这条写的是"回复超过 400 字就当满足" —— 那是把人格建在 UI 副作用上。
    // 现在情绪只由 character 事件决定，客户端不得从 agentResult 推断。
    final before = brain.mood;
    state.agentResult = 'x' * 800;
    state.notifyListeners();
    expect(brain.mood, before);
  });

  test('用户中断 → 委屈', () {
    state.agentStopped = '用户中断';
    state.notifyListeners();
    expect(brain.mood, PetMood.sad);
  });

  test('引擎掉线 → 慌', () {
    state.status = EngineStatus.offline;
    state.notifyListeners();
    expect(brain.mood, PetMood.panic);
  });

  test('强情绪会到期落回基线', () {
    clock.advance(const Duration(seconds: 100));
    brain.applyCharacter('content', '', 10);
    expect(brain.mood, PetMood.content);

    // 6 秒后强情绪到期。测试环境不起心跳，手动推一拍
    clock.advance(const Duration(seconds: 9));
    brain.tickNow();
    expect(brain.mood, isNot(PetMood.content));
  });

  test('正在跑的时候不许说话', () {
    state.agentResult = '答完了。';
    state.agentRunning = true;
    state.notifyListeners();
    expect(brain.bubble, isEmpty);
  });

  test('点她一定有反应（不受闸门限制）', () {
    brain.tap();
    expect(brain.bubble, isNotEmpty);
    expect(brain.mood, anyOf(PetMood.happy, PetMood.glance));
  });

  test('点她会转身', () {
    brain.tap();
    expect(brain.action, PetAction.turn);
  });

  test('引擎给的状态是权威：情绪和台词都照它', () {
    clock.advance(const Duration(seconds: 100));
    brain.applyCharacter('content', '摘要也刷新了', 62);
    expect(brain.mood, PetMood.content);
    expect(brain.bubble, '摘要也刷新了');
    expect(brain.affinity, 62);
  });

  test('引擎说 content 且她闲着 → 跳一下；随手答一句不跳', () {
    clock.advance(const Duration(seconds: 100));
    brain.applyCharacter('content', '', 10);
    expect(brain.action, PetAction.jump);

    brain.actionFinished();
    clock.advance(const Duration(seconds: 100));
    brain.applyCharacter('calm', '', 10);
    expect(brain.action, PetAction.idle);
  });

  test('pet_act 特意说的那句，不会被引擎摘句覆盖', () {
    clock.advance(const Duration(seconds: 100));
    brain.playRoutine('greet', text: '他的声音定下来了');
    clock.advance(const Duration(seconds: 3));
    brain.applyCharacter('content', '声线锚点也加上了', 10);
    expect(brain.bubble, '他的声音定下来了');
  });

  test('组合动作：走过去再转身，一步步接着播', () {
    expect(brain.playRoutine('walk_over', text: '我看看。'), isTrue);
    expect(brain.action, PetAction.walk);
    expect(brain.bubble, '我看看。');

    // 第一段播完，队列里还有 turn
    brain.actionFinished();
    expect(brain.action, PetAction.turn);

    // 第二段播完才回待机
    brain.actionFinished();
    expect(brain.action, PetAction.idle);
  });

  test('一次给多个动作，会依次排完', () {
    expect(brain.playRoutine('cheer,spin_hop', text: '好耶'), isTrue);
    expect(brain.action, PetAction.jump);        // cheer = [跳]
    brain.actionFinished();                      // spin_hop = [转, 跳]
    expect(brain.action, PetAction.turn);
    brain.actionFinished();
    expect(brain.action, PetAction.jump);
    brain.actionFinished();
    expect(brain.action, PetAction.idle);
  });

  test('只给台词不给动作：她开口说一句', () {
    clock.advance(const Duration(seconds: 100));
    expect(brain.playRoutine('', text: '我在。'), isTrue);
    expect(brain.bubble, '我在。');
    expect(brain.action, PetAction.idle);
  });

  test('未知动作名返回 false，不改变现有状态', () {
    expect(brain.playRoutine('不存在的动作'), isFalse);
    expect(brain.action, PetAction.idle);
  });

  test('每个组合动作的 id 都能反查到（给 LLM 的名单不能有错字）', () {
    for (final r in PetRoutine.values) {
      expect(PetRoutine.byId(r.id), r, reason: '${r.id} 反查失败');
      expect(r.steps, isNotEmpty, reason: '${r.id} 没有步骤');
    }
    // 名单要稳定：改了就得同步改引擎里的枚举
    expect(
      PetRoutine.values.map((r) => r.id).toSet(),
      {'walk_over', 'pace', 'spin_hop', 'peek', 'greet', 'cheer'},
    );
  });

  test('安静够久会自己走两步，动作播完回待机', () {
    expect(brain.action, PetAction.idle);
    clock.advance(const Duration(seconds: 50));
    brain.tickNow();
    expect(brain.action, PetAction.walk);
    brain.actionFinished();
    expect(brain.action, PetAction.idle);
  });
}
