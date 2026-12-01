import 'models.dart';

/// 一轮对话的开销摘要：耗时 + 入/出/缓存命中。
///
/// 单独抽出来是因为它是纯函数，能直接测边界（小于 1 秒、超过 1 分钟、只有缓存命中）；
/// 也免得面板里再散一堆格式化代码。
///
/// 单位统一用 k（用户要求），保留一位小数：6622 → 6.6k。
/// 老数据没有这些字段（都是 0），返回空串，界面上就不会出现一行空括号。
String agentCostLine(ChatTurn t) {
  if (!t.hasCost) return '';
  final parts = <String>[];
  if (t.elapsedMs > 0) parts.add(shortDuration(t.elapsedMs));
  if (t.inTokens > 0) parts.add('入 ${kilo(t.inTokens)}');
  if (t.outTokens > 0) parts.add('出 ${kilo(t.outTokens)}');
  if (t.cachedTokens > 0) {
    // **给命中率，不给绝对量。**
    // 「入 253.4k … 命中 223.9k」读者得自己除法才知道省了多少；
    // 而且这一行本来就窄，绝对量还更长。88% 一眼就懂。
    final cents = t.inTokens > 0 ? t.cachedTokens * 100 / t.inTokens : 100.0;
    parts.add('命中 ${cents.clamp(0, 100).round()}%');
  }
  // 积分制厂商这一轮花了多少：null 表示不计积分或还没结算完，就不显示
  if (t.creditsUsed != null) parts.add('积分 −${creditAmount(t.creditsUsed!)}');
  return parts.join(' · ');
}

/// 积分文案：整数不带小数点，小数留一位（上游有 12.5 这种值）。
String creditAmount(double v) {
  if ((v - v.roundToDouble()).abs() < 0.005) return '${v.round()}';
  return v.toStringAsFixed(1);
}

/// 12034 → "12.0k"；1620 → "1.6k"；**620 → "620"**（不是 "0.6k"，更不是 "0.0k"）
///
/// 一千以下不带单位：原来一律除以 1000 取一位小数，
/// 44 个输出 token 会显示成 `出 0.0k` —— 看起来像根本没记账。
String kilo(int n) {
  if (n < 1000) return '$n';
  return '${(n / 1000).toStringAsFixed(1)}k';
}

/// 820 → "820ms"；2668 → "2.7s"；72700 → "1m13s"
String shortDuration(int ms) {
  if (ms < 1000) return '${ms}ms';
  final sec = ms / 1000;
  if (sec < 60) return '${sec.toStringAsFixed(1)}s';
  final m = sec ~/ 60;
  final rest = (sec - m * 60).round();
  return '${m}m${rest.toString().padLeft(2, '0')}s';
}
