/// GB18030 解码（双字节区）。
///
/// 与 Python 版 `textio.decode_bytes` 的口径一致：读不出 UTF-8 的中文 txt
/// 按 GB18030 回落，输出同样的字符串。
///
/// **已知限制**：4 字节区（GB18030 扩展的生僻字）解成 U+FFFD。双字节区覆盖
/// GBK 全集 20902 汉字，现实里的中文稿子都在里面；真遇到扩展字再补表。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'gb18030_table.dart';


Uint16List? _codes;

Uint16List get _table => _codes ??= _decodeTable();

Uint16List _decodeTable() {
  final raw = base64.decode(gb18030TableB64);
  final view = ByteData.sublistView(raw);
  final out = Uint16List(gb18030PairCount);
  for (var i = 0; i < gb18030PairCount; i++) {
    out[i] = view.getUint16(i * 2, Endian.little);
  }
  return out;
}

/// lead/trail → 表内下标；超出双字节区返回 -1。
int _pairIndex(int lead, int trail) {
  if (lead < 0x81 || lead > 0xFE) return -1;
  if (trail < 0x40 || trail > 0xFE || trail == 0x7F) return -1;
  final row = lead - 0x81;
  final col = trail < 0x7F ? trail - 0x40 : trail - 0x41;
  return row * gb18030TrailCount + col;
}

/// 字节 → 文本。非法序列一律成 U+FFFD（和 `errors="replace"` 同义）。
String decodeGb18030(List<int> bytes) {
  final buf = StringBuffer();
  final table = _table;
  var i = 0;
  final n = bytes.length;
  while (i < n) {
    final b = bytes[i];
    if (b < 0x80) {
      buf.writeCharCode(b);
      i += 1;
      continue;
    }
    // 4 字节区：0x81-0xFE, 0x30-0x39, 0x81-0xFE, 0x30-0x39
    if (i + 3 < n &&
        b >= 0x81 &&
        b <= 0xFE &&
        bytes[i + 1] >= 0x30 &&
        bytes[i + 1] <= 0x39 &&
        bytes[i + 2] >= 0x81 &&
        bytes[i + 2] <= 0xFE &&
        bytes[i + 3] >= 0x30 &&
        bytes[i + 3] <= 0x39) {
      buf.writeCharCode(0xFFFD);
      i += 4;
      continue;
    }
    if (i + 1 < n) {
      final idx = _pairIndex(b, bytes[i + 1]);
      if (idx >= 0) {
        final cp = table[idx];
        buf.writeCharCode(cp == 0 ? 0xFFFD : cp);
        i += 2;
        continue;
      }
    }
    buf.writeCharCode(0xFFFD);
    i += 1;
  }
  return buf.toString();
}
