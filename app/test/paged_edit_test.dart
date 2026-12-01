// 知识库大文本分段编辑的回归测试。
//
// 背景：600KB 的中文资料（≈22 万字）整篇进 TextField 会冻住界面，
// 所以正文改成「分段编辑、保存时 join 回全文」。这里钉死两条不变式：
//   1. `splitPages(text).join() == text` —— 分段不许丢字；
//   2. 不切在代理对中间 —— 否则单段渲染 emoji 会变成方块。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/paged_edit.dart';

String _longText(int chars) {
  const unit = '他伸手把门带上。走廊里只剩下呼吸声，她靠在墙上，抬眼看他。';
  final b = StringBuffer();
  while (b.length < chars) {
    b.write(unit);
  }
  return b.toString();
}

void main() {
  test('拼回去必须逐字相等（600KB 量级）', () {
    final text = _longText(220000); // ≈ 660KB UTF-8
    final pages = splitPages(text);
    expect(pages.length, greaterThan(20));
    expect(pages.join(), text);
    for (final p in pages) {
      expect(p.length, lessThanOrEqualTo(kPageChars + 2));
    }
  });

  test('短文本不切', () {
    expect(splitPages(''), ['']);
    expect(splitPages('一'), ['一']);
    expect(splitPages('x' * kPageChars).length, 1);
    expect(splitPages('x' * (kPageChars + 1)).length, 2);
  });

  test('优先在空行处断段', () {
    final para = 'x' * 3999 + '\n\n';
    final text = List.filled(5, para).join();
    final pages = splitPages(text);
    expect(pages.join(), text);
    // 每段都该以空行收尾，而不是断在句中
    for (var i = 0; i < pages.length - 1; i++) {
      expect(pages[i].endsWith('\n\n'), isTrue, reason: '第 $i 段没落在空行上');
    }
  });

  test('不把 emoji 劈成两半', () {
    // 让一个四字节字符正好横跨 8000 边界
    final text = 'a' * (kPageChars - 1) + '😀' + 'b' * 100;
    final pages = splitPages(text);
    expect(pages.join(), text);
    for (final p in pages) {
      // 孤立代理独占一段会渲染成方块
      expect(p.runes.every((r) => r != 0xFFFD), isTrue);
      // 段尾不能是**高**代理（那说明代理对被从这里劈开了）；
      // 段首不能是**低**代理（同理，它是被丢下的后半截）。
      final last = p.codeUnitAt(p.length - 1);
      expect(last >= 0xD800 && last <= 0xDBFF, isFalse,
          reason: '段尾是孤立高代理');
      final first = p.codeUnitAt(0);
      expect(first >= 0xDC00 && first <= 0xDFFF, isFalse,
          reason: '段首是孤立低代理');
    }
  });

  test('粘贴超过一段时交给回调，返回的这一段不进编辑器以外的位置', () {
    String? seen;
    final f = CapPasteFormatter(
      limit: 100,
      pasteThreshold: 50,
      onOverflow: (incoming) {
        seen = incoming;
        return splitPages(incoming, pageChars: 100).first;
      },
    );
    final incoming = 'y' * 500;
    final out = f.formatEditUpdate(
      const TextEditingValue(text: ''),
      TextEditingValue(text: incoming),
    );
    expect(seen, incoming, reason: '整段必须交给回调，不能悄悄截断');
    expect(out.text.length, lessThanOrEqualTo(100));
    expect(out.selection.baseOffset, out.text.length);
  });

  test('小幅输入不受拦截', () {
    var called = false;
    final f = CapPasteFormatter(
      limit: 100,
      pasteThreshold: 50,
      onOverflow: (s) {
        called = true;
        return s;
      },
    );
    final out = f.formatEditUpdate(
      const TextEditingValue(text: 'ab'),
      const TextEditingValue(text: 'abcd'),
    );
    expect(called, isFalse);
    expect(out.text, 'abcd');
  });
}
