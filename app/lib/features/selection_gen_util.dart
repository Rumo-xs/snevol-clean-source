/// 生图条的三个纯函数：拼提示词、翻译错误、轻提示。
///
/// 抽出来的理由很实际：它们都是「输入→输出」的纯逻辑，最容易单测，
/// 也最容易被人改坏；混在 300 行的状态机里，改一句正则要翻半屏找位置。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_state.dart';
import '../core/theme.dart';

/// 拼最终发给生图模型的提示词。
///
/// 顺序是**用户要求在前**：seedream 对前面的词权重更高，
/// 用户明确写了"要什么"就应当压过原文摘录，原文只是取材。
String composePrompt(String picked, String hint) {
  final parts = <String>[
    if (hint.isNotEmpty) hint,
    if (picked.isNotEmpty) '画面取材（小说原文）：$picked',
  ];
  return parts.join('\n\n');
}

/// 把插图标记贴到选区所在**段落之后**，返回新正文与光标位置。
///
/// 不插在选区正中间：`InlineImageLayer` 把标记显成"行尾缩略块"，
/// 插在半句中间会把那一行撑成两截，读起来像错字。
(String, int) insertMarkAt(
  String text,
  int selectionEnd,
  String mark, {

  /// 标记后面补几个空行。
  ///
  /// 这不是凑数：纯文本内核里图片只能**覆盖**在正文上，正文不为它留白，
  /// 图就会压在下面的字上。补 8 行（默认行高下约 250px）刚好让 60% 的图有地方站，
  /// 又不会插出一大片空白 —— 图片层会按这段空行的实际像素高度自适应。
  int blankLines = 8,
}) {
  var end = text.indexOf('\n', selectionEnd);
  if (end < 0) end = text.length;
  final pad = '\n' * blankLines;
  final next = '${text.substring(0, end)}\n\n$mark\n$pad${text.substring(end)}';
  return (next, end + 2 + mark.length);
}

/// 给选区包一层标记（`**加粗**` / `_斜体_`），已经是包好的就去掉。
///
/// 纯文本内核没有真正的加粗，这里是**写出 Markdown 标记**：编辑器里看到的是
/// `**这样**`，导出 EPUB / 转 Word 时才变成粗体。这一点必须诚实标注 ——
/// 真正的所见即所得要换富文本内核，见 docs/RICH_TEXT_ROADMAP.md。
///
/// 两种"已包好"都要认：标记在选区**里面**（用户连 `**` 一起选中），
/// 和标记在选区**外侧**（用户只选了字）。
(String, TextSelection) toggleWrap(
  String text,
  TextSelection sel,
  String mark,
) {
  final start = sel.start.clamp(0, text.length);
  final end = sel.end.clamp(start, text.length);
  final picked = text.substring(start, end);

  // 开头/结尾的标记必须**恰好一层**：`**风雪**` 对 `*` 来说是两层（加粗），
  // 点斜体不该把它啃成单星号 —— 第一版实现真犯过这个错，被测试抓住了。
  final lead = _layers(picked, mark, fromStart: true);
  final tail = _layers(picked, mark, fromStart: false);
  if (lead == 1 && tail == 1 && picked.length > mark.length * 2) {
    final inner = picked.substring(mark.length, picked.length - mark.length);
    final next = text.replaceRange(start, end, inner);
    return (
      next,
      TextSelection(baseOffset: start, extentOffset: start + inner.length),
    );
  }

  final before = start >= mark.length
      ? text.substring(start - mark.length, start)
      : '';
  final after = end + mark.length <= text.length
      ? text.substring(end, end + mark.length)
      : '';
  // 外侧同理：`**` 里靠里的那个 `*` 不算"已经被斜体包住"
  final bareLeft =
      before == mark &&
      (start - mark.length - 1 < 0 || text[start - mark.length - 1] != mark[0]);
  final bareRight =
      after == mark &&
      (end + mark.length >= text.length || text[end + mark.length] != mark[0]);
  if (bareLeft && bareRight) {
    final next = text
        .replaceRange(end, end + mark.length, '')
        .replaceRange(start - mark.length, start, '');
    return (
      next,
      TextSelection(
        baseOffset: start - mark.length,
        extentOffset: end - mark.length,
      ),
    );
  }

  final wrapped = '$mark$picked$mark';
  final next = text.replaceRange(start, end, wrapped);
  return (
    next,
    TextSelection(
      baseOffset: start + mark.length,
      extentOffset: start + mark.length + picked.length,
    ),
  );
}

/// 数一段文本首/尾连续叠了几层 mark（`**` 对 `*` 是两层）。
int _layers(String s, String mark, {required bool fromStart}) {
  var n = 0;
  if (fromStart) {
    while (s.length - n >= mark.length &&
        s.substring(n, n + mark.length) == mark) {
      n += mark.length;
    }
  } else {
    while (s.length - n >= mark.length &&
        s.substring(s.length - n - mark.length, s.length - n) == mark) {
      n += mark.length;
    }
  }
  return n ~/ mark.length;
}

/// 删掉选区，光标留在原处。
(String, TextSelection) deleteSelection(String text, TextSelection sel) {
  final start = sel.start.clamp(0, text.length);
  final end = sel.end.clamp(start, text.length);
  return (
    text.replaceRange(start, end, ''),
    TextSelection.collapsed(offset: start),
  );
}

/// 用一段文本替换选区（粘贴用）。
(String, TextSelection) replaceSelection(
  String text,
  TextSelection sel,
  String insert,
) {
  final start = sel.start.clamp(0, text.length);
  final end = sel.end.clamp(start, text.length);
  final next = text.replaceRange(start, end, insert);
  return (next, TextSelection.collapsed(offset: start + insert.length));
}

/// 选区的文字操作入口。返回一句给用户看的话（成功/失败），null 表示无需提示。
///
/// 放在这里而不是 State 里：全是「读文本 → 算新文本 → 写回」，
/// 顺手就能单测；State 只负责弹条和 toast。
Future<String?> runTextOp(
  TextEditingController editor,
  String op, {
  required VoidCallback onFind,
}) async {
  final sel = editor.selection;
  final text = editor.text;
  if (!sel.isValid || sel.start > text.length || sel.end > text.length) {
    return '先在正文里选一段';
  }
  final picked = text.substring(sel.start, sel.end);

  switch (op) {
    case 'copy':
      if (picked.isEmpty) return '选区是空的';
      await Clipboard.setData(ClipboardData(text: picked));
      return '已复制 ${picked.length} 字';
    case 'cut':
      if (picked.isEmpty) return '选区是空的';
      await Clipboard.setData(ClipboardData(text: picked));
      _apply(editor, deleteSelection(text, sel));
      return '已剪切 ${picked.length} 字';
    case 'paste':
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final clip = data?.text ?? '';
      if (clip.isEmpty) return '剪贴板里没有文本';
      _apply(editor, replaceSelection(text, sel, clip));
      return '已粘贴 ${clip.length} 字';
    case 'bold':
      _apply(editor, toggleWrap(text, sel, '**'));
      return null;
    case 'italic':
      _apply(editor, toggleWrap(text, sel, '_'));
      return null;
    case 'delete':
      if (picked.isEmpty) return '选区是空的';
      _apply(editor, deleteSelection(text, sel));
      return '已删除 ${picked.length} 字';
    case 'find':
      onFind();
      return null;
  }
  return null;
}

void _apply(TextEditingController editor, (String, TextSelection) result) {
  editor.value = TextEditingValue(text: result.$1, selection: result.$2);
}

/// 把引擎/上游的错误翻成人话。
///
/// 引擎把 `{code,message,hint}` 原样放在错误里（HTTP 侧是一段 JSON，
/// 进程内是 `LocalError` 的 message）。这里只捞 message/hint，
/// 别把整段 JSON 糊到那条只有一行的横条上。
String friendlyError(Object e) {
  final raw = e.toString();
  String pick(String key) {
    final m = RegExp('"$key"\\s*:\\s*"([^"]*)"').firstMatch(raw);
    return m?.group(1) ?? '';
  }

  final msg = pick('message');
  final hint = pick('hint');
  if (msg.isEmpty) {
    final t = raw.replaceAll('\n', ' ');
    return t.length <= 140 ? t : '${t.substring(0, 140)}…';
  }
  return hint.isEmpty ? msg : '$msg\n$hint';
}

/// 轻提示。
///
/// 不引 `provider_actions.dart` 里那个 `ghostToast`：为了一行 SnackBar
/// 把整个厂商编辑逻辑拖进正文浮层的依赖里不划算。
void showGenToast(BuildContext context, String text) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(text, style: ui(12, color: T.text)),
      backgroundColor: T.surfaceAlt,
      duration: const Duration(seconds: 2),
    ),
  );
}

/// 生成一张插图并插到选区所在段落之后。返回 (标记, 错误文案)，二者必有其一。
///
/// 抽到 util 是为了让 State 只留"弹条/收起/进度"这类界面状态，
/// 也为了这条链路能脱离 Widget 直接测。
Future<(String?, String?)> generateIllustrationFor(
  AppState state,
  TextSelection sel, {
  required String provider,
  required String model,
  required String hint,
}) async {
  final pid = state.currentProject?.id ?? '';
  if (pid.isEmpty) return (null, '这本书还没打开');
  final text = state.editor.text;
  if (!sel.isValid || sel.end > text.length) return (null, '选区无效');
  final picked = text.substring(sel.start, sel.end).trim();
  if (picked.isEmpty && hint.isEmpty) return (null, '先选一段正文，或写一句要求');

  try {
    final r = await state.client.generateImage(
      projectId: pid,
      prompt: composePrompt(picked, hint),
      provider: provider,
      model: model,
      size: '2K',
      title: state.currentChapterId ?? '',
    );
    final shot = (r['image'] as Map?)?.cast<String, dynamic>() ?? const {};
    final mark = '${shot['markdown'] ?? ''}';
    if (mark.isEmpty) return (null, '引擎没返回插图标记');
    final (next, caret) = insertMarkAt(text, sel.end, mark);
    state.editor.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
    state.markDirty();
    return (mark, null);
  } catch (e) {
    return (null, friendlyError(e));
  }
}
