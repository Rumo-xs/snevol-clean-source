/// 文本读写的唯一入口 —— 与 Python 的 `engine/snevol/textio.py` 一一对应。
///
/// 为什么非得有这一层：Windows 上的中文文本不是「一种」编码。
/// - 记事本「UTF-8」另存带 BOM（EF BB BF），JSON 解析器遇到它会直接抛；
/// - 从别处拷来的 txt 常常是 GBK/GB18030；
/// - 同步盘写一半、杀软隔离失败，会留下 0 字节或半截文件。
///
/// 规则（和 Python 版完全一致）：先按 UTF-8（含 BOM）严格解，失败再按 GB18030；
/// 都不行才带替换符硬解 —— 宁可显示乱码，也不能一个字都读不出来。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'gb18030.dart';


class DecodedText {
  const DecodedText(this.text, this.encoding);

  final String text;

  /// `utf-8` / `gb18030` / `utf-8/replace`，只用于日志与排查。
  final String encoding;

  @override
  String toString() => 'DecodedText(${text.length} chars, $encoding)';
}

const List<int> _bom = [0xEF, 0xBB, 0xBF];

/// 字节 → (文本, 编码)。
DecodedText decodeBytes(List<int> raw) {
  if (raw.isEmpty) return const DecodedText('', 'utf-8');
  final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
  final body = _stripBom(bytes);
  try {
    return DecodedText(utf8.decode(body, allowMalformed: false), 'utf-8');
  } on FormatException {
    return DecodedText(decodeGb18030(body), 'gb18030');
  }
}

Uint8List _stripBom(Uint8List bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == _bom[0] &&
      bytes[1] == _bom[1] &&
      bytes[2] == _bom[2]) {
    return Uint8List.sublistView(bytes, 3);
  }
  return bytes;
}

/// 读文本文件，BOM 与 GBK 都能吃。文件不存在/读不了返回空串。
String readText(File file) {
  try {
    return decodeBytes(file.readAsBytesSync()).text;
  } on FileSystemException {
    return '';
  }
}

/// 读 JSON，BOM 容忍。坏 JSON / 空文件返回 null（不抛）。
Object? readJson(File file) {
  final text = readText(file).trim();
  if (text.isEmpty) return null;
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

/// 粗判二进制：前 4KB 里出现 NUL 就当二进制。
bool looksBinary(List<int> raw, {int sample = 4096}) {
  final end = raw.length < sample ? raw.length : sample;
  for (var i = 0; i < end; i++) {
    if (raw[i] == 0) return true;
  }
  return false;
}

/// 解码时是否出现过替换符（= 编码判断错了）。
bool hasReplacement(String text) => text.contains('\uFFFD');
