/// 双格式存储的回归：老书逐字节不变、新书落 XML、往返不漂移。
///
///   dart run bin/doc_format_check.dart
///
/// 这一组比文档转换的单测更重要：`writeChapter` 是全书唯一的正文写入口，
/// 判错格式的代价是用户稿子被当成 XML 解析成空。
library;

import 'dart:io';

import '../lib/src/store.dart';

void check(String name, bool ok, String got) {
  stdout.writeln('${ok ? "OK  " : "FAIL"} $name${ok ? '' : '  → $got'}');
  if (!ok) exitCode = 1;
}

void main() {
  final tmp = Directory.systemTemp.createTempSync('snevol-fmt-');
  final v1 = ProjectStore('${tmp.path}/old');
  final v2 = ProjectStoreV2('${tmp.path}/new');

  const body = '风雪里的宫城。她没回头。\n\n**这一句是加粗**，_这一句是斜体_。\n\n'
      '![风雪|w=80|align=right](images/img002.png)\n\n收尾一段。';

  try {
    // ---------- 老书：一个字都不能变 ----------
    final old = v1.create('老书');
    v1.addChapter(old.id, '第一章');
    v1.writeChapter(old.id, 'ch001', body);

    final oldFile = v1.chapterFile(old.id, 'ch001');
    check('老书仍写 .md', oldFile.path.endsWith('.md'), oldFile.path);
    check('老书内容逐字节一致', oldFile.readAsStringSync() == body,
        oldFile.readAsStringSync());
    check('老书读回一致', v1.readChapter(old.id, 'ch001') == body,
        v1.readChapter(old.id, 'ch001'));
    check('老书格式判定为 md', v1.docFormatOf(old.id) == 'md',
        v1.docFormatOf(old.id));

    // 再存一次（模拟反复保存），仍不能变
    v1.writeChapter(old.id, 'ch001', body);
    check('老书二次保存不变', oldFile.readAsStringSync() == body, '变化了');

    // ---------- 新书：落 XML，读回是 Markdown ----------
    final book = v2.create('新书');
    check('新书标记为 xml', v2.docFormatOf(book.id) == 'xml',
        v2.docFormatOf(book.id));

    v2.addChapter(book.id, '第一章');
    final newFile = v2.chapterFile(book.id, 'ch001');
    check('新书写 .xml', newFile.path.endsWith('.xml'), newFile.path);

    v2.writeChapter(book.id, 'ch001', body);
    final onDisk = newFile.readAsStringSync();
    check('磁盘上是 XML 头', onDisk.startsWith('<?xml'), onDisk.split('\n').first);
    check('磁盘上有段落标签', onDisk.contains('<p>'), onDisk);
    check('磁盘上是 <b> 不是星号', onDisk.contains('<b>这一句是加粗</b>'), onDisk);
    check('磁盘上是 <i> 不是下划线', onDisk.contains('<i>这一句是斜体</i>'), onDisk);
    check('磁盘上是 <img/>', onDisk.contains('<img src="images/img002.png"'), onDisk);

    final back = v2.readChapter(book.id, 'ch001');
    check('读回来是 Markdown', back == body, back);

    // ---------- 幂等：反复保存不允许漂移 ----------
    v2.writeChapter(book.id, 'ch001', back);
    check('二次保存字节完全一致', newFile.readAsStringSync() == onDisk,
        '发生了漂移 —— 每次保存都会改写用户的文件');
    v2.writeChapter(book.id, 'ch001', v2.readChapter(book.id, 'ch001'));
    check('三次保存仍一致', newFile.readAsStringSync() == onDisk, '继续漂移');

    // ---------- 快照 / 回滚 ----------------
    v2.writeChapter(book.id, 'ch001', '改过的内容。');
    final snaps = v2.listSnapshots(book.id, 'ch001');
    check('写入变化会留快照', snaps.isNotEmpty, '${snaps.length}');
    if (snaps.isNotEmpty) {
      final stamp = '${snaps.last['id'] ?? snaps.last['stamp'] ?? ''}';
      if (stamp.isNotEmpty) {
        v2.restore(book.id, 'ch001', stamp);
        check('回滚后读回 Markdown 可读', v2.readChapter(book.id, 'ch001').isNotEmpty,
            v2.readChapter(book.id, 'ch001'));
        check('回滚后磁盘仍是 XML',
            newFile.readAsStringSync().startsWith('<?xml'), '回滚把格式写坏了');
      }
    }

    // ---------- 自愈：老书目录里出现 .xml ----------
    final legacy = v2.create('混合书');
    final stray = File('${tmp.path}/new/${legacy.id}/chapters/ch009.xml')
      ..createSync(recursive: true);
    stray.writeAsStringSync('<?xml version="1.0" encoding="UTF-8"?>\n'
        '<doc v="1">\n<p>来自 XML 的一段。</p>\n</doc>\n');
    check('已存在的 .xml 被优先认', v2.readChapter(legacy.id, 'ch009') == '来自 XML 的一段。',
        v2.readChapter(legacy.id, 'ch009'));
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  }
}
