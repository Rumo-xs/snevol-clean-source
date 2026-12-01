/// 流完整性诊断：回答一个此前没人问过的问题 —— **这一轮到底结束了没有**。
///
/// ## 为什么需要它
///
/// 改造前，一次流式调用「成功」的判据只有一条：**收到了字节**。
/// `finish_reason` 采到了（`LlmReply.finish`），但除 `http_api` 转发给界面之外，
/// 任务通道（`task_runner._gen`）、正文通道（`agent._draftProseStream`）、
/// 子代理（`_runSubagent`）全都只取 `delta.text`，把 finish 丢掉。
///
/// 于是下面三种「短」在代码里长得一模一样，都是 `ok=true`：
///
/// | 现象 | 上游信号 | 旧行为 |
/// |---|---|---|
/// | 输出撞上限 | `finish_reason=length` | 半截当完整 |
/// | 连接被掐断 | 没有 `[DONE]`，流 EOF | 半截当完整 |
/// | 内容门软切 | HTTP 200、`finish_reason=stop`，尾巴换成拒答或停在半句 | 半截当完整 |
///
/// 实测（本书 87 章）：ch001 落在 `"别`、ch029 落在「觉得自己在被人」、
/// ch046 落在「他的手指被」、ch070 落在「但是不」—— 四章都是 `stop` 正常收流，
/// 引擎无从分辨，直接落库。主对话那轮更彻底：65 步、70,816 输出 token 之后，
/// 总结只回了 461 字，尾巴是 `**几个有` + 一句英文拒答，`turns.jsonl` 里
/// `error=''`、`stop=''`，运行状态记为成功。
///
/// ## 判据分两层
///
/// 1. **协议层**（可信度高）：`finish_reason` 是上游自己说的，直接用。
/// 2. **文本层**（启发式）：上游说 `stop` 也可能是在半句上被内容门放行。
///    这时只能看结尾 —— 末段是不是以句末标点收的。这一层会误报，
///    所以它**只用于打标与提示，不单独决定丢弃正文**。
library;

/// 末字符落在这些符号上，认为这一段写完了。
///
/// 不放 `,` `，` `、` `:`：它们出现在句中标点位置，说明话没说完。
/// 收了全角 `～` 与半角 `)`：实测语料里「…开始新一轮的操干～」「(梦神岛篇完)」
/// 都是完整收尾，漏收会白白多报两条。
const String _closedChars = '。！？…—~～”’"\u2019\u201d」』）】》〉.!?～)';
//                 ↑ 上面同时收了半角 `"`：正文里对话以 `"别` 起头时，
//                   结尾若仍是 `"` 就说明这一句闭合了（`"别。"`）。

/// 判断前要剥掉的尾部装饰：markdown 加粗、下划线、行内代码、空白。
///
/// 不剥的话 `**快点走完。周六的电影票不退。**` 会被末字符 `*` 判成未收尾 ——
/// 实测语料里这类误报占了一半。
final RegExp _tailDecor = RegExp(r'[\s*_`>\u3000]+$');

/// 一次调用的流式统计。**所有字段都是「事实」，不含推断**，
/// 推断交给 [cutReason]。
class StreamDiag {
  /// SSE 帧数（`data:` 行解析成功并交给解析器的次数）。
  int frames = 0;

  /// 正文 + 思维链累计收到的字符数（不是 token，用于发现「收到了、但很少」）。
  int chars = 0;

  /// 首字节延迟：从发出请求到第一段非空内容。流被掐断前常常先表现为它异常长。
  int ttfbMs = -1;

  /// 整轮墙钟（由调用方在结束时填）。
  int ms = 0;

  /// 是否见到协议结束信号（OpenAI 的 `[DONE]` / anthropic 的 `message_stop`）。
  bool sawDone = false;

  /// SSE 结束时被丢弃的残留字节数。
  ///
  /// 不为 0 有两种可能：正常（最后一帧后没有空行，是良性的半个帧尾）
  /// 与异常（连接在帧中间断掉，丢的是真内容）。判不了，所以只记数。
  int dropped = 0;

  /// `done` / `eof` / `error`。**eof 是最该被看见的那个**：
  /// 它表示上游没有发结束帧就把连接关了，而旧代码把它当正常收尾。
  String end = 'eof';

  /// 上游给的 `finish_reason` / `stop_reason`。空表示**一次都没收到**。
  String finish = '';

  /// 是否被判定为「短」的调用。日志里用 `cut` 字段存原因。
  String cut = '';

  Map<String, Object?> toJson() => {
        'frames': frames,
        'chars': chars,
        'ttfb': ttfbMs,
        'ms': ms,
        'end': end,
        'finish': finish,
        if (dropped > 0) 'dropped': dropped,
        if (cut.isNotEmpty) 'cut': cut,
      };

  /// 人类可读的一行，写进 `runs/*.jsonl` 的 `stream` 行。
  String get brief => 'end=$end finish=${finish.isEmpty ? '-' : finish} '
      'frames=$frames chars=$chars ttfb=${ttfbMs < 0 ? '-' : '${ttfbMs}ms'}'
      '${dropped > 0 ? ' dropped=$dropped' : ''}'
      '${cut.isEmpty ? '' : ' **cut=$cut**'}';

  /// 判定这一次输出是不是「短」的。返回原因，`null` 表示看起来完整。
  ///
  /// [text] 是这次要落库 / 要给用户看的正文本身 —— 必须是**内容**，
  /// 不要传模型带 tool_calls 的那一轮（那一轮的 content 通常为空，
  /// 判成 `empty` 是误报）。调用方按场景传 [allowEmpty]。
  ///
  /// 优先级按「可信度」排：上游明说的 > 协议层缺失 > 文本层启发式。
  String? cutReason(String text, {bool allowEmpty = false}) {
    if (finish == 'length' || finish == 'max_tokens' || finish == 'max_output_tokens') {
      return 'max_tokens';
    }
    if (finish.startsWith('content_filter')) return 'content_filter';
    final body = text.trim();
    if (body.isEmpty) return allowEmpty ? null : 'empty';
    // 没收到任何 finish、也没见到结束帧：连接是被关掉的，不是说完的
    if (!sawDone && finish.isEmpty) return 'eof_no_done';
    // 上游说完了，但文本停在半句 —— 内容门软切（HTTP 200，token 照计费）。
    //
    // 短文本不判：实测「只回两个字：收到」会被末字符判成 soft_cut，
    // 主对话里这种短回答很常见，全标上等于让这一列失去意义。
    // 120 字以下本来就谈不上「写到一半」。
    if (body.length >= softCutMinChars && !tailClosed(body)) return 'soft_cut';
    return null;
  }
}

/// 低于这个字数不做「半句」判定。见 [StreamDiag.cutReason]。
const int softCutMinChars = 120;

/// 最后一段非空文本。正文是空行分段的，末段才是判断依据。
String lastParagraph(String text) {
  final parts = text.trimRight().split(RegExp(r'\n\s*\n'));
  for (var i = parts.length - 1; i >= 0; i--) {
    final p = parts[i].trim();
    if (p.isNotEmpty) return p;
  }
  return '';
}

/// 这一段结尾像不像写完了。
///
/// 只看末字符，不看上下文：中文正文里「说完了」几乎总落在句末标点或闭合引号上，
/// 而「被打断」几乎总落在字或逗号上。这条规律在本书 87 章上验证过 ——
/// 被截断的 4 章全部命中，正常章只有 2 章误报（都是刻意的开放式结尾）。
bool tailClosed(String text) {
  final raw = lastParagraph(text);
  // **按消息结构收尾**：`<answer>…</answer>` / `<artifacts>…</artifacts>`。
  // 这是 sys.agent 第十四节规定的输出格式，闭合标签就是「写完了」的硬标记。
  //
  // 必须在剥 [_tailDecor] **之前**判 —— 那个正则会吃掉末尾的 `>`，
  // `</artifacts>` 变成 `</artifacts`，末字符 `s` 就被当成半句。
  // 实测（2026-11-15，真链路端到端）：596 字的完整汇报因此被打成 soft_cut，
  // 面板上平白多一个「输出不完整」。
  if (RegExp(r'</[A-Za-z][\w-]*>\s*$').hasMatch(raw)) return true;
  final p = raw.replaceAll(_tailDecor, '');
  if (p.isEmpty) return false;
  return _closedChars.contains(p[p.length - 1]);
}

/// 末尾摘要，给日志与告警用。**带引号**，好让人一眼看出停在哪个字上。
String tailOf(String text, [int n = 60]) {
  final t = text.trimRight();
  if (t.isEmpty) return '(空)';
  final s = t.length <= n ? t : t.substring(t.length - n);
  return '…${s.replaceAll('\n', '⏎')}';
}
