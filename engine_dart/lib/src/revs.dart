/// 知识库版本库：内容寻址的 blob + 每份资料一条版本链。
///
/// **纯 Dart 内部实现，不依赖 git 二进制**（引擎要跑 Android，那里没有 git），
/// 也不在 `project/` 里另起仓库（那个目录在 .gitignore 里，两套 git 只会让人困惑）。
///
/// 只需要三件事：看历史、比差异、能回退。分支/合并/远端都不需要，
/// 所以这里的模型比 git 简单一个量级：
///
///   blob   —— 按内容 sha1 命名，同内容只存一份（跨项目、跨资料去重）
///   chain  —— 每份资料一条有序版本链，只追加，永不改写
///
/// 历史只增不改是这套东西可以被信任的前提：任何"恢复"都是追加一版，
/// 而不是把链截回去。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'paths.dart';

/// 一条版本记录。
class RevEntry {
  const RevEntry({
    required this.rev,
    required this.ts,
    required this.by,
    this.bytes = 0,
    this.chars = 0,
    this.tomb = false,
    this.note = '',
  });

  final String rev;
  final double ts;

  /// 谁改的：`ui` / `agent` / `agent:editor` / `import` / `ui.restore`
  final String by;
  final int bytes;
  final int chars;

  /// 删除标记。删掉的版本仍然可读 —— 删错了要能捞回来。
  final bool tomb;

  /// 补充说明，比如 `restore from ab12cd34`
  final String note;

  Map<String, Object?> toJson() => {
        'rev': rev,
        'ts': ts,
        'by': by,
        if (bytes > 0) 'bytes': bytes,
        if (chars > 0) 'chars': chars,
        if (tomb) 'tomb': true,
        if (note.isNotEmpty) 'note': note,
      };

  static RevEntry fromJson(Map<String, Object?> j) => RevEntry(
        rev: '${j['rev'] ?? ''}',
        ts: (j['ts'] as num?)?.toDouble() ?? 0,
        by: '${j['by'] ?? ''}',
        bytes: (j['bytes'] as num?)?.toInt() ?? 0,
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        tomb: j['tomb'] == true,
        note: '${j['note'] ?? ''}',
      );
}

/// 单份资料的版本上限。超过就折叠：留首版 + 每 20 版留一版 + 最近 50 版。
const int maxRevisions = 200;
const int keepTail = 50;
const int keepEvery = 20;

/// 单份正文超过这个大小就不记历史（防止一次误粘贴 60 万字把版本库撑爆）。
const int maxBlobBytes = 2 * 1024 * 1024;

class RevStore {
  RevStore(this.root);

  /// 工作区根（`store.root`），blob 统一放在 `<root>/_shared/revs/` 下。
  final String root;

  String get _blobRoot => joinPath([root, '_shared', 'revs']);

  String _blobPath(String rev) =>
      joinPath([_blobRoot, rev.substring(0, 2), '$rev.md']);

  /// 记一版。返回新版本号；内容与链尾相同则返回 null（内容没变不产生版本）。
  ///
  /// `text` 传的是**改动后的内容**。删除时传 null 且 `tomb: true`。
  String? record({
    required File chainFile,
    required String key,
    required String text,
    required String actor,
    bool tomb = false,
    String note = '',
  }) {
    final bytes = utf8.encode(text);
    if (bytes.length > maxBlobBytes) return null;

    final rev = _sha1Hex(bytes);
    final chain = _readChain(chainFile);
    final list = chain[key] ?? <RevEntry>[];

    // 内容没变：不产生空版本（否则每点一次保存链条就长一截）
    if (!tomb && list.isNotEmpty && list.last.rev == rev && !list.last.tomb) {
      return null;
    }

    if (bytes.isNotEmpty) _writeBlob(rev, bytes);

    list.add(RevEntry(
      rev: tomb ? (list.isEmpty ? '' : list.last.rev) : rev,
      ts: DateTime.now().millisecondsSinceEpoch / 1000.0,
      by: actor,
      bytes: bytes.length,
      chars: text.replaceAll(RegExp(r'\s'), '').length,
      tomb: tomb,
      note: note,
    ));
    chain[key] = _prune(list);
    _writeChain(chainFile, chain);
    return rev;
  }

  List<RevEntry> history(File chainFile, String key) =>
      _readChain(chainFile)[key] ?? const [];

  /// 读某个版本的内容。版本不存在（或 blob 丢了）返回 null。
  String? read(String rev) {
    if (rev.isEmpty) return null;
    try {
      final f = File(_blobPath(rev));
      if (!f.existsSync()) return null;
      return f.readAsStringSync();
    } catch (_) {
      return null;
    }
  }

  // ---- 内部 ----

  List<RevEntry> _prune(List<RevEntry> list) {
    if (list.length <= maxRevisions) return list;
    final keep = <RevEntry>[];
    for (var i = 0; i < list.length; i++) {
      final isFirst = i == 0;
      final nearTail = i >= list.length - keepTail;
      final everyNth = i % keepEvery == 0;
      if (isFirst || nearTail || everyNth) keep.add(list[i]);
    }
    return keep;
  }

  Map<String, List<RevEntry>> _readChain(File f) {
    try {
      if (!f.existsSync()) return <String, List<RevEntry>>{};
      final j = jsonDecode(f.readAsStringSync());
      if (j is! Map) return <String, List<RevEntry>>{};
      final out = <String, List<RevEntry>>{};
      for (final e in j.entries) {
        final v = e.value;
        if (v is! List) continue;
        out['${e.key}'] = [
          for (final x in v)
            if (x is Map) RevEntry.fromJson(x.map((k, y) => MapEntry('$k', y)))
        ];
      }
      return out;
    } catch (_) {
      // 链坏了当空处理，不要把整页知识库带崩
      return <String, List<RevEntry>>{};
    }
  }

  void _writeChain(File f, Map<String, List<RevEntry>> chain) {
    f.parent.createSync(recursive: true);
    final body = jsonEncode({
      for (final e in chain.entries)
        e.key: [for (final r in e.value) r.toJson()]
    });
    // 先写临时文件再改名：中途被杀不会留下半截 JSON
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(body, flush: true);
    tmp.renameSync(f.path);
  }

  void _writeBlob(String rev, List<int> bytes) {
    final f = File(_blobPath(rev));
    if (f.existsSync() && f.lengthSync() == bytes.length) return; // 已有同内容
    f.parent.createSync(recursive: true);
    final tmp = File('${f.path}.tmp');
    tmp.writeAsBytesSync(Uint8List.fromList(bytes), flush: true);
    tmp.renameSync(f.path);
  }
}

// ---------------------------------------------------------------- SHA-1
//
// 标准库没有 sha1。内容寻址只需要"同内容同名字、不同内容几乎不同名"，
// sha1 够用且实现短（碰撞概率远低于知识库这个量级）。
// 不用 FNV 之类弱 hash：内容寻址一旦撞车就是"两个版本互相覆盖"，代价太大。

const int _mask32 = 0xFFFFFFFF;

int _rotl(int x, int n) => ((x << n) | (x >> (32 - n))) & _mask32;

String _sha1Hex(List<int> data) {
  final bitLen = data.length * 8;
  final withPad = <int>[...data, 0x80];
  while (withPad.length % 64 != 56) {
    withPad.add(0);
  }
  final lenBytes = ByteData(8)..setUint64(0, bitLen, Endian.big);
  withPad.addAll(lenBytes.buffer.asUint8List());

  var h0 = 0x67452301;
  var h1 = 0xEFCDAB89;
  var h2 = 0x98BADCFE;
  var h3 = 0x10325476;
  var h4 = 0xC3D2E1F0;

  final w = Uint32List(80);
  for (var off = 0; off < withPad.length; off += 64) {
    for (var i = 0; i < 16; i++) {
      final p = off + i * 4;
      w[i] = (withPad[p] << 24) |
          (withPad[p + 1] << 16) |
          (withPad[p + 2] << 8) |
          withPad[p + 3];
    }
    for (var i = 16; i < 80; i++) {
      w[i] = _rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    var a = h0, b = h1, c = h2, d = h3, e = h4;
    for (var i = 0; i < 80; i++) {
      int f, k;
      if (i < 20) {
        f = (b & c) | (~b & d);
        k = 0x5A827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = 0x6ED9EBA1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = 0x8F1BBCDC;
      } else {
        f = b ^ c ^ d;
        k = 0xCA62C1D6;
      }
      final tmp = (_rotl(a, 5) + (f & _mask32) + e + k + w[i]) & _mask32;
      e = d;
      d = c;
      c = _rotl(b, 30);
      b = a;
      a = tmp;
    }
    h0 = (h0 + a) & _mask32;
    h1 = (h1 + b) & _mask32;
    h2 = (h2 + c) & _mask32;
    h3 = (h3 + d) & _mask32;
    h4 = (h4 + e) & _mask32;
  }

  final out = StringBuffer();
  for (final h in [h0, h1, h2, h3, h4]) {
    out.write(h.toRadixString(16).padLeft(8, '0'));
  }
  return out.toString();
}

/// 行级 diff（LCS）。给界面显示「这版改了什么」用。
///
/// 返回的行以 ` ` / `+` / `-` 开头，和 git 的习惯一致。
List<String> diffLines(String oldText, String newText) {
  final a = const LineSplitter().convert(oldText);
  final b = const LineSplitter().convert(newText);

  // LCS 表。资料通常几百行，O(nm) 完全够；超长文本先退化成"整体替换"，
  // 免得为了看一眼历史把界面卡住。
  if (a.length * b.length > 4_000_000) {
    return [
      for (final l in a) '-$l',
      for (final l in b) '+$l',
    ];
  }

  final dp = List.generate(a.length + 1, (_) => List.filled(b.length + 1, 0));
  for (var i = a.length - 1; i >= 0; i--) {
    for (var j = b.length - 1; j >= 0; j--) {
      dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : (dp[i + 1][j] > dp[i][j + 1] ? dp[i + 1][j] : dp[i][j + 1]);
    }
  }

  final out = <String>[];
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    if (a[i] == b[j]) {
      out.add(' ${a[i]}');
      i++;
      j++;
    } else if (dp[i + 1][j] >= dp[i][j + 1]) {
      out.add('-${a[i]}');
      i++;
    } else {
      out.add('+${b[j]}');
      j++;
    }
  }
  while (i < a.length) {
    out.add('-${a[i]}');
    i++;
  }
  while (j < b.length) {
    out.add('+${b[j]}');
    j++;
  }
  return out;
}
