/// SHA-1。只为了算正文指纹（`content_hash`），不用于安全场景。
///
/// 为什么不引 `package:crypto`：本包刻意零依赖（见 pubspec 注释），
/// 而这里只需要一个 60 行的标准实现；顺带保证与 Python `hashlib.sha1` 同结果。
library;

import 'dart:typed_data';

const List<int> _k = [
  0x5A827999, 0x6ED9EBA1, 0x8F1BBCDC, 0xCA62C1D6,
];

int _rotl(int x, int n) => ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF;

/// 返回 40 位小写十六进制摘要。
String sha1Hex(List<int> message) {
  final h = <int>[0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];

  final bitLen = message.length * 8;
  final withOne = <int>[...message, 0x80];
  while (withOne.length % 64 != 56) {
    withOne.add(0);
  }
  final data = BytesBuilder()..add(withOne);
  for (var i = 7; i >= 0; i--) {
    data.addByte((bitLen >> (i * 8)) & 0xFF);
  }
  final bytes = data.toBytes();

  final w = Uint32List(80);
  for (var chunk = 0; chunk < bytes.length; chunk += 64) {
    for (var i = 0; i < 16; i++) {
      final o = chunk + i * 4;
      w[i] = (bytes[o] << 24) | (bytes[o + 1] << 16) | (bytes[o + 2] << 8) | bytes[o + 3];
    }
    for (var i = 16; i < 80; i++) {
      w[i] = _rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (var i = 0; i < 80; i++) {
      int f, k;
      if (i < 20) {
        f = (b & c) | ((~b & 0xFFFFFFFF) & d);
        k = _k[0];
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = _k[1];
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = _k[2];
      } else {
        f = b ^ c ^ d;
        k = _k[3];
      }
      final temp = (_rotl(a, 5) + f + e + k + w[i]) & 0xFFFFFFFF;
      e = d;
      d = c;
      c = _rotl(b, 30);
      b = a;
      a = temp;
    }
    h[0] = (h[0] + a) & 0xFFFFFFFF;
    h[1] = (h[1] + b) & 0xFFFFFFFF;
    h[2] = (h[2] + c) & 0xFFFFFFFF;
    h[3] = (h[3] + d) & 0xFFFFFFFF;
    h[4] = (h[4] + e) & 0xFFFFFFFF;
  }

  final out = StringBuffer();
  for (final v in h) {
    out.write(v.toRadixString(16).padLeft(8, '0'));
  }
  return out.toString();
}
