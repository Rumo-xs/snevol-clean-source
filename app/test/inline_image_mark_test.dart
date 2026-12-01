import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/features/inline_images.dart';

/// 插图标记语法是界面与 agent 工具之间的**唯一契约**：
/// 引擎 `illustration_tools.dart` 写出来的 `![标题|w=..|align=..](...)`，
/// 界面必须能读回去，反过来也一样。这里钉死解析与改写。
void main() {
  test('能读回引擎写的排版参数', () {
    final (title, opts) =
        InlineImageLayer.parseLabel('风雪|w=80|align=right');
    expect(title, '风雪');
    expect(opts['w'], '80');
    expect(opts['align'], 'right');
  });

  test('纯标题的旧标记照样能读', () {
    final (title, opts) = InlineImageLayer.parseLabel('ch006');
    expect(title, 'ch006');
    expect(opts, isEmpty);
  });

  test('改写宽度与对齐后仍能解析', () {
    const old = '![ch006](images/img002.png)';
    final next = InlineImageLayer.rewrite(old, '40', 'left');
    expect(next, '![ch006|w=40|align=left](images/img002.png)');
    final (title, opts) =
        InlineImageLayer.parseLabel(InlineImageLayer.mark.firstMatch(next)!.group(1)!);
    expect(title, 'ch006');
    expect(opts['w'], '40');
    expect(opts['align'], 'left');
  });

  test('重复改写不会叠加参数', () {
    const a = '![风雪|w=80|align=right](images/x.png)';
    final b = InlineImageLayer.rewrite(a, '60', 'center');
    expect(b, '![风雪|w=60|align=center](images/x.png)');
    expect(InlineImageLayer.mark.allMatches(b).length, 1);
  });
}
