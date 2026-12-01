// 「请求日志」永远显示「暂无」的回归测试。
//
// 引擎 `/v1/usage/recent` 返回的 `ok` 是 **bool**，前端以前写的是
// `(j['ok'] as num?)?.toInt() == 1` —— 对 bool 直接抛 CastError，
// 整条记录解析失败，`loadRuns()` 的 catch 又把异常吞掉，
// 于是面板永远是「暂无」，而 usage.jsonl 里躺着几千行。
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/models.dart';

void main() {
  test('ok 为 bool 时能解析（引擎现在的形态）', () {
    final r = RunLog.fromJson({
      'id': 12,
      'task': 'agent',
      'model': 'jethub/buddy/deepseek-v4.1-flash',
      'input_tokens': 2007259,
      'output_tokens': 70816,
      'cached_tokens': 922624,
      'ok': true,
      'error': '',
      'duration_ms': 3833,
      'finish': 'stop',
      'end': 'done',
      'cut': 'max_tokens',
    });
    expect(r.ok, isTrue);
    expect(r.inputTokens, 2007259);
    expect(r.finish, 'stop');
    expect(r.streamEnd, 'done');
    expect(r.cut, 'max_tokens');
  });

  test('ok 为数字 1 / 0 时仍然兼容（老接口形态）', () {
    expect(RunLog.fromJson({'ok': 1}).ok, isTrue);
    expect(RunLog.fromJson({'ok': 0}).ok, isFalse);
  });

  test('缺字段不抛（老账本没有 finish / end / cut）', () {
    final r = RunLog.fromJson({'task': 'write', 'ok': true});
    expect(r.ok, isTrue);
    expect(r.finish, '');
    expect(r.streamEnd, '');
    expect(r.cut, '');
    expect(r.cost, 0);
  });
}
