import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/features/selection_gen_util.dart';

/// 选区的文字操作（加粗/斜体/删除/粘贴）是纯文本变换，必须钉死边界：
/// 同一个按钮点两次要回到原样，两种"已包好"的形态都要认。
void main() {
  test('加粗：选区里没有标记时包一层', () {
    const text = '风雪很大。';
    final sel = const TextSelection(baseOffset: 0, extentOffset: 2);
    final (next, s) = toggleWrap(text, sel, '**');
    expect(next, '**风雪**很大。');
    // 光标仍落在"风雪"上，方便再点一次取消
    expect(next.substring(s.start, s.end), '风雪');
  });

  test('加粗：再点一次去掉（标记在选区内）', () {
    const text = '**风雪**很大。';
    final (next, _) = toggleWrap(
        text, const TextSelection(baseOffset: 0, extentOffset: 6), '**');
    expect(next, '风雪很大。');
  });

  test('加粗：只选了字、标记在外侧也能去掉', () {
    const text = '**风雪**很大。';
    final (next, _) = toggleWrap(
        text, const TextSelection(baseOffset: 2, extentOffset: 4), '**');
    expect(next, '风雪很大。');
  });

  test('斜体用下划线，不会把加粗的星号吃掉', () {
    // 斜体标记是 `_x_` 而不是 `*x*`：中文里 `李*文` 这种打码会让星号配对误伤
    const text = '**风雪**很大。';
    final (next, _) = toggleWrap(
        text, const TextSelection(baseOffset: 2, extentOffset: 4), '_');
    expect(next, '**_风雪_**很大。');
  });

  test('删除选区后光标落在原位', () {
    const text = '风雪很大。';
    final (next, s) =
        deleteSelection(text, const TextSelection(baseOffset: 2, extentOffset: 4));
    expect(next, '风雪。');
    expect(s.baseOffset, 2);
  });

  test('粘贴替换选区', () {
    const text = '风雪很大。';
    final (next, s) = replaceSelection(
        text, const TextSelection(baseOffset: 2, extentOffset: 4), '刺骨');
    expect(next, '风雪刺骨。');
    expect(s.baseOffset, 4);
  });

  test('插入插图会在标记后留出空行（图片要站位）', () {
    final (next, caret) = insertMarkAt('第一段。', 4, '![风雪](images/a.png)');
    final i = next.indexOf('![风雪]');
    final after = next.substring(next.indexOf(')', i) + 1);
    // 标记后至少 8 个换行：正文不为图片留白，图就只能压成一条
    expect(after.startsWith('\n' * 8), isTrue,
        reason: '标记后是：${after.replaceAll('\n', '⏎')}');
    expect(caret, greaterThan(0));
  });

  test('越界选区被夹住，不抛异常', () {
    const text = '短。';
    final (next, _) =
        deleteSelection(text, const TextSelection(baseOffset: 0, extentOffset: 99));
    expect(next, '');
  });
}
