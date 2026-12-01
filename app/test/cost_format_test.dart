import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/cost_format.dart';
import 'package:snevol/core/models.dart';

/// 面板上那行"2.7s · 入 6.6k · 出 0.2k"的排版规则，全是边界活，钉住。
void main() {
  ChatTurn turn({
    int elapsed = 0,
    int inTok = 0,
    int outTok = 0,
    int cached = 0,
  }) =>
      ChatTurn(
        instruction: 'x',
        answer: 'y',
        elapsedMs: elapsed,
        inTokens: inTok,
        outTokens: outTok,
        cachedTokens: cached,
      );

  test('单位统一 k，保留一位小数', () {
    expect(kilo(6622), '6.6k');
    expect(kilo(12034), '12.0k');
    // 一千以下不带单位：44 个输出 token 显示成 0.0k 会让人以为没记账
    expect(kilo(620), '620');
    expect(kilo(44), '44');
    expect(kilo(0), '0');
  });

  test('耗时：毫秒 / 秒 / 分', () {
    expect(shortDuration(820), '820ms');
    expect(shortDuration(2668), '2.7s');
    expect(shortDuration(72700), '1m13s');
  });

  test('四项齐全时的顺序与分隔', () {
    final line = agentCostLine(turn(
      elapsed: 2668, inTok: 6622, outTok: 214, cached: 5120));
    expect(line, '2.7s  ·  入 6.6k  ·  出 214  ·  命中 5.1k');
  });

  test('没有缓存命中就不出现"命中"', () {
    expect(agentCostLine(turn(elapsed: 1200, inTok: 900, outTok: 80)),
        '1.2s  ·  入 900  ·  出 80');
  });

  test('老数据（全 0）返回空串，界面不出现空行', () {
    expect(agentCostLine(turn()), '');
    expect(ChatTurn(instruction: 'x').hasCost, isFalse);
  });

  test('只有耗时也照样显示', () {
    expect(agentCostLine(turn(elapsed: 900)), '900ms');
  });

  test('从引擎 JSON 解析出这四项', () {
    final t = ChatTurn.fromJson({
      'instruction': 'a',
      'answer': 'b',
      'step_count': 3,
      'elapsed_ms': 2668,
      'input_tokens': 6622,
      'output_tokens': 214,
      'cached_tokens': 5120,
    });
    expect(t.stepCount, 3);
    expect(t.elapsedMs, 2668);
    expect(t.inTokens, 6622);
    expect(t.outTokens, 214);
    expect(t.cachedTokens, 5120);
    expect(t.hasCost, isTrue);
  });
}
