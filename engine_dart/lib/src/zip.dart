/// 极简 ZIP 读取器：只做「解开一个技能包」这一件事。
///
/// 为什么自己写而不是引 `package:archive`：本包刻意零依赖（见 pubspec 注释），
/// 而且这里只需要读、不需要写、不需要加密、不需要分卷。
///
/// 支持两种压缩方法：
///   - 0 = stored（原样）
///   - 8 = deflate（用 dart:io 的 `ZLibDecoder(raw: true)` —— 解 raw deflate，
///        不需要 zlib 头）
///
/// 防御：条目数 / 单文件 / 总量 / 压缩比都有上限，避免「解压炸弹」把内存吃光。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'gb18030.dart';

class ZipError implements Exception {
  ZipError(this.message);

  final String message;

  @override
  String toString() => 'ZipError: $message';
}

class ZipEntry {
  ZipEntry(this.name, this.bytes, {this.isDirectory = false});

  final String name;
  final Uint8List bytes;
  final bool isDirectory;
}

const int maxEntries = 400;
const int maxTotalBytes = 32 * 1024 * 1024;
const int maxFileBytes = 6 * 1024 * 1024;
const int maxRatio = 300;

int _read16(Uint8List b, int o) => b[o] | (b[o + 1] << 8);

int _read32(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

/// 找 EOCD（文件结尾中央目录记录）。从尾部往前扫，最多 66KB。
int _findEocd(Uint8List b) {
  final start = b.length - 22;
  final limit = start - 65536 < 0 ? 0 : start - 65536;
  for (var i = start; i >= limit; i--) {
    if (b[i] == 0x50 && b[i + 1] == 0x4B && b[i + 2] == 0x05 && b[i + 3] == 0x06) {
      return i;
    }
  }
  return -1;
}

/// 解压整个 zip。目录项会被跳过（但仍占条目配额）。
List<ZipEntry> readZip(Uint8List bytes) {
  final eocd = _findEocd(bytes);
  if (eocd < 0) throw ZipError('不是有效的 zip（找不到中央目录）');

  final count = _read16(bytes, eocd + 10);
  final cdOffset = _read32(bytes, eocd + 16);
  if (count > maxEntries) throw ZipError('条目太多（$count > $maxEntries）');
  if (cdOffset <= 0 || cdOffset >= bytes.length) throw ZipError('中央目录偏移异常');

  var total = 0;
  var p = cdOffset;
  final out = <ZipEntry>[];
  for (var i = 0; i < count; i++) {
    if (p + 46 > bytes.length || _read32(bytes, p) != 0x02014b50) {
      throw ZipError('中央目录损坏（第 ${i + 1} 项）');
    }
    final flags = _read16(bytes, p + 8);
    final method = _read16(bytes, p + 10);
    final compSize = _read32(bytes, p + 20);
    final rawSize = _read32(bytes, p + 24);
    final nameLen = _read16(bytes, p + 28);
    final extraLen = _read16(bytes, p + 30);
    final commentLen = _read16(bytes, p + 32);
    final localOffset = _read32(bytes, p + 42);

    final nameBytes = Uint8List.sublistView(bytes, p + 46, p + 46 + nameLen);
    final name = _decodeName(nameBytes, flags);

    if (rawSize > maxFileBytes) {
      throw ZipError('$name 太大（${rawSize ~/ 1024}KB）');
    }
    if (rawSize > 0 && compSize > 0 && rawSize ~/ (compSize == 0 ? 1 : compSize) > maxRatio) {
      throw ZipError('$name 压缩比异常，疑似解压炸弹');
    }
    total += rawSize;
    if (total > maxTotalBytes) throw ZipError('解压后超过 ${maxTotalBytes ~/ 1024 ~/ 1024}MB');

    final isDir = name.endsWith('/');
    if (isDir) {
      p += 46 + nameLen + extraLen + commentLen;
      continue;
    }

    // 本地头：真正的数据偏移要看它（不能直接用中央目录里的字段）
    if (localOffset + 30 > bytes.length || _read32(bytes, localOffset) != 0x04034b50) {
      throw ZipError('$name 的本地头损坏');
    }
    final localNameLen = _read16(bytes, localOffset + 26);
    final localExtraLen = _read16(bytes, localOffset + 28);
    final dataStart = localOffset + 30 + localNameLen + localExtraLen;
    if (dataStart + compSize > bytes.length) throw ZipError('$name 的数据越界');

    final raw = Uint8List.sublistView(bytes, dataStart, dataStart + compSize);
    Uint8List data;
    if (method == 0) {
      data = Uint8List.fromList(raw);
    } else if (method == 8) {
      try {
        data = Uint8List.fromList(ZLibDecoder(raw: true).convert(raw));
      } catch (e) {
        throw ZipError('$name 解压失败：$e');
      }
    } else {
      throw ZipError('$name 用了不支持的压缩方式（$method）');
    }
    out.add(ZipEntry(name, data));

    p += 46 + nameLen + extraLen + commentLen;
  }
  return out;
}

/// zip 里的文件名：优先 UTF-8（flag bit 11），否则试 UTF-8 再退 GB18030。
/// Windows 上打的包经常是 GBK 文件名，直接当 UTF-8 会得到一串替换符。
String _decodeName(Uint8List raw, int flags) {
  final utf8Flag = (flags & 0x800) != 0;
  if (utf8Flag) return utf8.decode(raw, allowMalformed: true);
  try {
    return utf8.decode(raw);
  } on FormatException {
    return decodeGb18030(raw);
  }
}

/// 把一个 zip 解成「路径 → 内容」。目录不出现。
Map<String, Uint8List> unzip(Uint8List bytes) => {
      for (final e in readZip(bytes)) _normalize(e.name): e.bytes,
    };

/// 归一化路径：去掉前导 `./`、反斜杠统一、挡掉 `..`。
String _normalize(String name) {
  var p = name.replaceAll('\\', '/');
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  final parts = <String>[];
  for (final seg in p.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      throw ZipError('zip 里含越界路径：$name');
    }
    parts.add(seg);
  }
  return parts.join('/');
}

// ---------------------------------------------------------------- 写

/// CRC32 查表（IEEE 多项式，与 zip 规范一致）。
final Uint32List _crcTable = () {
  final t = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    t[i] = c;
  }
  return t;
}();

int _crc32(List<int> data) {
  var c = 0xFFFFFFFF;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// 打一个 zip。**所有条目都用 stored（不压缩）**。
///
/// 为什么不压缩：EPUB 规范要求 `mimetype` 必须是第一个条目且不压缩，
/// 混用两种方式就得再写一套 raw-deflate 编码器；而正文本身熵不高，
/// 压不压差别有限 —— 换来的是这 60 行可以一眼看完。
/// 条目顺序按传入顺序，调用方负责把 `mimetype` 放第一个。
Uint8List writeZip(List<ZipEntry> entries) {
  final out = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);
  var offset = 0;

  for (final e in entries) {
    final name = utf8.encode(e.name);
    final crc = _crc32(e.bytes);
    final len = e.bytes.length;

    final head = ByteData(30)
      ..setUint32(0, 0x04034B50, Endian.little)   // local file header
      ..setUint16(4, 20, Endian.little)           // version needed
      ..setUint16(6, 0x0800, Endian.little)       // 文件名用 UTF-8
      ..setUint16(8, 0, Endian.little)            // stored
      ..setUint16(10, 0, Endian.little)           // time
      ..setUint16(12, 0, Endian.little)           // date
      ..setUint32(14, crc, Endian.little)
      ..setUint32(18, len, Endian.little)         // compressed
      ..setUint32(22, len, Endian.little)         // uncompressed
      ..setUint16(26, name.length, Endian.little)
      ..setUint16(28, 0, Endian.little);          // extra
    out
      ..add(head.buffer.asUint8List())
      ..add(name)
      ..add(e.bytes);

    final cd = ByteData(46)
      ..setUint32(0, 0x02014B50, Endian.little)   // central directory
      ..setUint16(4, 20, Endian.little)           // version made by
      ..setUint16(6, 20, Endian.little)           // version needed
      ..setUint16(8, 0x0800, Endian.little)
      ..setUint16(10, 0, Endian.little)           // stored
      ..setUint16(12, 0, Endian.little)
      ..setUint16(14, 0, Endian.little)
      ..setUint32(16, crc, Endian.little)
      ..setUint32(20, len, Endian.little)
      ..setUint32(24, len, Endian.little)
      ..setUint16(28, name.length, Endian.little)
      ..setUint16(30, 0, Endian.little)           // extra
      ..setUint16(32, 0, Endian.little)           // comment
      ..setUint16(34, 0, Endian.little)           // disk
      ..setUint16(36, 0, Endian.little)           // internal attr
      ..setUint32(38, 0, Endian.little)           // external attr
      ..setUint32(42, offset, Endian.little);     // 本地头偏移
    central
      ..add(cd.buffer.asUint8List())
      ..add(name);

    offset += 30 + name.length + len;
  }

  final cdBytes = central.takeBytes();
  out.add(cdBytes);

  final eocd = ByteData(22)
    ..setUint32(0, 0x06054B50, Endian.little)
    ..setUint16(8, entries.length, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, cdBytes.length, Endian.little)
    ..setUint32(16, offset, Endian.little);
  out.add(eocd.buffer.asUint8List());

  return out.takeBytes();
}
