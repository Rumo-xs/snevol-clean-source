/// 与 pydantic 输出逐字节一致的 JSON 序列化。
///
/// 为什么不用 `jsonEncode`：Dart 的标准实现是紧凑格式（`{"a":1}`），
/// 而引擎落盘用的是 `model_dump_json(indent=2, ensure_ascii=False)`。
/// 重构期要求「同一本书两边读写结果一样」，所以连缩进、键序、浮点写法都要对上：
///
/// - 键序 = 模型字段声明顺序（Dart 的 Map 保持插入顺序，正好够用）
/// - 2 空格缩进，`": "` 分隔，数组/对象每项独占一行
/// - 空数组写 `[]`、空对象写 `{}`（pydantic 不换行）
/// - 字符串只转义 `"` `\` 与不可见字符，中文原样输出（ensure_ascii=False）
/// - 浮点用最短往返表示（`1.0` 而不是 `1`），和 Python 的 repr 一致
library;

/// 把对象写成 pydantic 风格的缩进 JSON。
String writeJson(Object? value, {int indent = 2, int level = 0}) {
  final pad = ' ' * (indent * level);
  final inner = ' ' * (indent * (level + 1));

  if (value == null) return 'null';
  if (value is bool) return value ? 'true' : 'false';
  if (value is int) return '$value';
  if (value is double) return _fmtDouble(value);
  if (value is String) return _quote(value);

  if (value is List) {
    if (value.isEmpty) return '[]';
    final parts = value.map((e) => inner + writeJson(e, indent: indent, level: level + 1));
    return '[\n${parts.join(',\n')}\n$pad]';
  }

  if (value is Map<String, Object?>) {
    if (value.isEmpty) return '{}';
    final parts = value.entries.map(
      (e) => '$inner${_quote(e.key)}: ${writeJson(e.value, indent: indent, level: level + 1)}',
    );
    return '{\n${parts.join(',\n')}\n$pad}';
  }

  throw ArgumentError('无法序列化的类型：${value.runtimeType}');
}

/// Python 的 float repr：整数值也带 `.0`，其余交给 Dart 的最短往返表示。
String _fmtDouble(double v) {
  if (v.isNaN) return 'NaN';
  if (v.isInfinite) return v > 0 ? 'Infinity' : '-Infinity';
  final s = v.toString();
  // Dart 对 1e21 以上会用科学计数法，Python 也是；这里只补 .0
  if (!s.contains('.') && !s.contains('e') && !s.contains('E')) return '$s.0';
  return s;
}

String _quote(String s) {
  final buf = StringBuffer('"');
  for (final rune in s.runes) {
    switch (rune) {
      case 0x22:
        buf.write(r'\"');
      case 0x5C:
        buf.write(r'\\');
      case 0x08:
        buf.write(r'\b');
      case 0x0C:
        buf.write(r'\f');
      case 0x0A:
        buf.write(r'\n');
      case 0x0D:
        buf.write(r'\r');
      case 0x09:
        buf.write(r'\t');
      default:
        if (rune < 0x20) {
          buf.write('\\u${rune.toRadixString(16).padLeft(4, '0')}');
        } else {
          buf.writeCharCode(rune);
        }
    }
  }
  buf.write('"');
  return buf.toString();
}
