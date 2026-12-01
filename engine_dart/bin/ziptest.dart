// ZIP 解压 + 技能包导入的验收。
//
// 这里自己**造 zip**（stored 与 deflate 两种、含中文文件名、含越界路径），
// 因为要验的正是"真实世界里的包长什么样"：Windows 打的包文件名是 GBK、
// GitHub 下的包多套一层目录、坏包会试图写到 ../ 去。
//
//   dart run bin/ziptest.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

// ---------------------------------------------------------------- 造 zip

class _Entry {
  _Entry(this.name, this.data, {this.deflate = false, this.utf8Name = true});
  final String name;
  final Uint8List data;
  final bool deflate;
  final bool utf8Name;
}

Uint8List buildZip(List<_Entry> entries) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  final offsets = <int>[];

  for (final e in entries) {
    final nameBytes = e.utf8Name
        ? Uint8List.fromList(utf8.encode(e.name))
        : Uint8List.fromList(_gbk(e.name));
    final payload = e.deflate
        ? Uint8List.fromList(ZLibEncoder(raw: true).convert(e.data))
        : e.data;
    final crc = _crc32(e.data);
    final offset = out.length;
    offsets.add(offset);

    final local = BytesBuilder()
      ..add(_u32(0x04034b50))
      ..add(_u16(20))                         // version needed
      ..add(_u16(e.utf8Name ? 0x800 : 0))     // flags
      ..add(_u16(e.deflate ? 8 : 0))          // method
      ..add(_u16(0))                          // time
      ..add(_u16(0))                          // date
      ..add(_u32(crc))
      ..add(_u32(payload.length))
      ..add(_u32(e.data.length))
      ..add(_u16(nameBytes.length))
      ..add(_u16(0))
      ..add(nameBytes);
    out.add(local.toBytes());
    out.add(payload);

    central.add(_u32(0x02014b50));
    central.add(_u16(20));
    central.add(_u16(20));
    central.add(_u16(e.utf8Name ? 0x800 : 0));
    central.add(_u16(e.deflate ? 8 : 0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u32(crc));
    central.add(_u32(payload.length));
    central.add(_u32(e.data.length));
    central.add(_u16(nameBytes.length));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u32(0));
    central.add(_u32(offset));
    central.add(nameBytes);
  }

  final cdOffset = out.length;
  final cd = central.toBytes();
  out.add(cd);
  out.add(_u32(0x06054b50));
  out.add(_u16(0));
  out.add(_u16(0));
  out.add(_u16(entries.length));
  out.add(_u16(entries.length));
  out.add(_u32(cd.length));
  out.add(_u32(cdOffset));
  out.add(_u16(0));
  return out.toBytes();
}

Uint8List _u16(int v) => Uint8List.fromList([v & 0xFF, (v >> 8) & 0xFF]);

Uint8List _u32(int v) => Uint8List.fromList(
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);

/// 只为测试里造一个 GBK 文件名：用 codeunit 反查我们的表太麻烦，
/// 这里直接写死几个常用汉字（技能、说明、参考）。
List<int> _gbk(String text) {
  const table = {
    '技': [0xBC, 0xBC], '能': [0xC4, 0xDC], '说': [0xCB, 0xB5],
    '明': [0xC3, 0xF7], '参': [0xB2, 0xCE], '考': [0xBF, 0xBC],
    '文': [0xCE, 0xC4], '件': [0xBC, 0xFE], '.': [0x2E], 'm': [0x6D],
    'd': [0x64], '/': [0x2F],
  };
  final out = <int>[];
  for (final ch in text.split('')) {
    final v = table[ch];
    if (v == null) {
      out.addAll(utf8.encode(ch));
    } else {
      out.addAll(v);
    }
  }
  return out;
}

int _crc32(Uint8List data) {
  var crc = 0xFFFFFFFF;
  for (final b in data) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}

// ---------------------------------------------------------------- 测试

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-zip-');
  final store = ProjectStoreV2(tmp.path);
  final book = store.create('技能测试');
  final sk = SkillStore(store);

  try {
    // ---- 1. 解压：stored 与 deflate 都要对
    final zip = buildZip([
      _Entry('a.md', Uint8List.fromList(utf8.encode('第一段内容'))),
      _Entry('dir/b.txt', Uint8List.fromList(utf8.encode('x' * 400)),
          deflate: true),
    ]);
    final files = unzip(zip);
    eq('zip/解出两个文件', files.length, 2);
    eq('zip/stored 内容', utf8.decode(files['a.md']!), '第一段内容');
    eq('zip/deflate 内容', files['dir/b.txt']!.length, 400);

    // ---- 2. 中文文件名（GBK 编码、没打 UTF-8 标记）
    final gbkZip = buildZip([
      _Entry('技能说明.md', Uint8List.fromList(utf8.encode('中文名')), utf8Name: false),
    ]);
    final gbkFiles = unzip(gbkZip);
    eq('zip/GBK 文件名', gbkFiles.keys.first, '技能说明.md');

    // ---- 3. 越界路径必须被挡
    var traversal = false;
    try {
      unzip(buildZip([
        _Entry('../evil.sh', Uint8List.fromList(utf8.encode('rm -rf /'))),
      ]));
    } on ZipError {
      traversal = true;
    }
    check('zip/挡掉越界路径', traversal);

    // ---- 4. 坏包要报错而不是静默
    var bad = false;
    try {
      readZip(Uint8List.fromList(List.filled(100, 7)));
    } on ZipError {
      bad = true;
    }
    check('zip/坏包报错', bad);

    // ---- 5. 技能包安装（多套一层目录 + frontmatter）
    final skillZip = buildZip([
      _Entry('novel/SKILL.md', Uint8List.fromList(utf8.encode('''
---
name: 文风规范
description: 冷硬、短句、少形容词
auto_load: true
version: 1.0
---

# 文风规范

写正文时保持短句。
'''))),
      _Entry('novel/reference/例文.md', Uint8List.fromList(utf8.encode('例文正文'))),
    ]);
    final installed = sk.install(pid: book.id,
        zipBytes: skillZip, autoLoad: true);
    eq('skill/slug', installed.slug, 'skill');
    eq('skill/名字来自 frontmatter', installed.name, '文风规范');
    eq('skill/描述', installed.description, '冷硬、短句、少形容词');
    eq('skill/文件数（SKILL.md + 1）', installed.files, 2);
    check('skill/落了目录',
        Directory('${sk.rootOf(book.id)}/${installed.slug}').existsSync());
    eq('skill/附录保留', sk.readFile(book.id, installed.slug, 'reference/例文.md'), '例文正文');

    // ---- 6. 用 markdown 直接装（界面的"粘贴安装"）
    final pasted = sk.install(pid: book.id, markdown: '''
---
name: 对白节奏
description: 对话要短
---
# 对白节奏
''');
    eq('skill/同名冲突要顺延', pasted.slug, 'skill-2');
    check('skill/两条都在', sk.list(book.id).length == 2,
        '${sk.list(book.id).map((s) => s.slug)}');

    // ---- 7. 开关、自动加载、删除
    final toggled = sk.setFlags(book.id, installed.slug, enabled: false);
    eq('skill/关掉', toggled.enabled, false);
    eq('skill/自动加载不受影响', toggled.autoLoad, true);
    eq('skill/关掉的不进自动注入', sk.autoLoaded(book.id).length, 0);
    sk.setFlags(book.id, installed.slug, enabled: true);
    eq('skill/开回来进自动注入', sk.autoLoaded(book.id).length, 1);

    check('skill/删除成功', sk.remove(book.id, pasted.slug));
    eq('skill/删除后只剩一条', sk.list(book.id).length, 1);

    // ---- 8. 路径穿越防不住就等于把整个磁盘交出去了
    var fileTraversal = false;
    try {
      sk.readFile(book.id, installed.slug, '../../../etc/passwd');
    } on SkillError {
      fileTraversal = true;
    }
    check('skill/读文件挡越界', fileTraversal);

    var badSlug = false;
    try {
      sk.readFile(book.id, '../x', 'SKILL.md');
    } on SkillError {
      badSlug = true;
    }
    check('skill/挡非法 slug', badSlug);

    // ---- 9. 重装同名要覆盖且保留开关
    sk.setFlags(book.id, installed.slug, autoLoad: false);
    final again = sk.install(pid: book.id, zipBytes: skillZip);
    eq('skill/重装不新增', sk.list(book.id).length, 1);
    eq('skill/重装保留开关', again.autoLoad, false);
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  final total = _pass + _fails.length;
  if (_fails.isEmpty) {
    stdout.writeln('全部通过：$total 项');
    exit(0);
  }
  stdout.writeln('通过 $_pass / $total，失败 ${_fails.length}：');
  for (final f in _fails) {
    stdout.writeln('  ✗ $f');
  }
  exit(1);
}
