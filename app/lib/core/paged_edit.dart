/// 超大正文的分段编辑：把「一篇资料」切成若干段，编辑器只承载当前段。
///
/// ## 为什么需要
///
/// 知识库里粘一篇 600KB 的资料（中文约 22 万字）时，界面会直接冻住。
/// 原因不在引擎 —— 实测 `addDoc` 只花 126ms、建索引 329ms；
/// 是 `TextField`（以及只读态的 markdown 渲染）在承担 22 万个字符的
/// 布局与光标运算，Flash 时代的老问题在 Flutter 上依然成立，Debug 尤甚。
///
/// 两条路：
/// - 把文本挡在 `EditableText` 之外（[CapPasteFormatter]）；
/// - 只渲染一段（页面自己按 [splitPages] 切）。
///
/// 不变式只有一条：**`splitPages(text).join() == text`**。
/// 分段只是视图，保存时必须逐字拼回去 —— 任何"顺手 trim 一下"都会丢稿。
library;

import 'package:flutter/services.dart';

/// 一段最多多少字进编辑器。
///
/// 8000 是个折中：中文 8000 字在 14 号字下约 200 行，编辑滚动尚可，
/// 布局开销也远低于让 `EditableText` 吃六位数。
const int kPageChars = 8000;

/// 按字数切段，切点尽量落在空行 / 换行上。
///
/// 找不到自然断点就硬切：宁可断在句子中间，也不能丢字符。
List<String> splitPages(String text, {int pageChars = kPageChars}) {
  if (text.length <= pageChars) return [text];
  final out = <String>[];
  var i = 0;
  while (i < text.length) {
    var end = i + pageChars;
    if (end >= text.length) {
      out.add(text.substring(i));
      break;
    }
    final floor = i + pageChars ~/ 2;
    final blank = text.lastIndexOf('\n\n', end);
    final line = text.lastIndexOf('\n', end);
    if (blank >= floor) {
      end = blank + 2;
    } else if (line >= floor) {
      end = line + 1;
    }
    // **不要切在代理对中间**：`substring` 按 UTF-16 码元切，emoji 会被劈成
    // 两个孤立代理 —— 拼回去虽然一样，但单段渲染时会变成方块/乱码。
    if (end < text.length && end > i + 1 && _isLowSurrogate(text.codeUnitAt(end))) {
      end -= 1;
    }
    out.add(text.substring(i, end));
    i = end;
  }
  return out;
}

bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

/// 把**超长粘贴**挡在编辑器之外。
///
/// `TextInputFormatter` 是唯一能在文本进入 `EditableText` **之前**插手的地方：
/// 返回什么，编辑器就显示什么。
///
/// 它不丢内容 —— 整段交给 [onOverflow] 拆页，编辑器只接过"该显示的那一段"。
class CapPasteFormatter extends TextInputFormatter {
  CapPasteFormatter({
    required this.limit,
    required this.onOverflow,
    this.pasteThreshold = 2000,
  });

  /// 一段最多多少字。
  final int limit;

  /// 一次涌入超过这么多字符才当成「整篇粘贴」。
  ///
  /// 正常输入、小幅拖拽粘贴不该被拆页；只有整篇灌进来才需要分页。
  final int pasteThreshold;

  /// 收到超长文本，返回编辑器应当显示的内容（分页由调用方负责）。
  final String Function(String incoming) onOverflow;

  @override
  TextEditingValue formatEditUpdate(
      TextEditingValue oldValue, TextEditingValue newValue) {
    final added = newValue.text.length - oldValue.text.length;
    if (added < pasteThreshold) return newValue;
    if (newValue.text.length <= limit) return newValue;
    final keep = onOverflow(newValue.text);
    // 光标放到末尾：用户刚粘完，视线本来就在那儿。
    return TextEditingValue(
      text: keep,
      selection: TextSelection.collapsed(offset: keep.length),
    );
  }
}
