import 'dart:convert';
import 'dart:io';
import 'package:snevol_engine/snevol_engine.dart';

Future<void> main() async {
  final root = Directory('${Directory.current.path}/.epub-smoke');
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);
  Paths.homeOverride = '${root.path}/home';
  Paths.projectsOverride = '${root.path}/projects';
  Paths.ensureDirs();

  const ffmpegExe = 'D:/agame/ffmpeg-n9.0-latest-win64-gpl-9.0/bin/ffmpeg.exe';
  if (!File(ffmpegExe).existsSync()) throw StateError('需要 ffmpeg 造图');
  final img = '${root.path}/p.png';
  final r = await Process.run(ffmpegExe, [
    '-y', '-f', 'lavfi', '-i', 'color=c=0x334455:s=400x600', '-frames:v', '1', img,
  ]);
  if (r.exitCode != 0) throw StateError('${r.stderr}');

  final store = ProjectStoreV2('${root.path}/projects');
  final p = store.create('EPUB 图测试');
  final cb = store.addChapter(p.id, '第一章 有图');
  final c2 = store.addChapter(p.id, '第二章 无图');

  final assets = BookAssets(store);
  assets.setCover(p.id, img);
  final row = assets.addImage(p.id, img, title: '插图');

  final body = '第一段正文。\n\n![插图](images/${row['file']})\n\n第二段正文。';
  store.writeChapter(p.id, cb.id, body);
  store.writeChapter(p.id, c2.id, '没有图的一章。');

  final bookDir = '${root.path}/projects/${p.id}';
  final bytes = buildEpub(store.get(p.id)!, {
    cb.id: body,
    c2.id: '没有图的一章。',
  }, bookDir: bookDir);

  final out = File('${root.path}/out.epub')..writeAsBytesSync(bytes, flush: true);
  print('epub ${out.lengthSync()} bytes');

  final entries = readZip(bytes);
  final names = entries.map((e) => e.name).toList();
  _expect(names.contains('OEBPS/images/cover.png'), '封面被打进包');
  _expect(names.contains('OEBPS/images/${row['file']}'), '插图被打进包');
  final xhtml = utf8.decode(entries
      .firstWhere((e) => e.name == 'OEBPS/text/${cb.id}.xhtml')
      .bytes);
  _expect(xhtml.contains('<img src="../images/${row['file']}"'), 'xhtml 里有 img 标签');
  _expect(!xhtml.contains('![插图]'), '图片标记不再以原文出现');
  final opf = utf8.decode(entries.firstWhere((e) => e.name == 'OEBPS/content.opf').bytes);
  _expect(opf.contains('properties="cover-image"'), 'opf 声明了封面');
  _expect(opf.contains('media-type="image/png"'), 'opf 里有图片 media-type');
  final css = utf8.decode(entries.firstWhere((e) => e.name == 'OEBPS/style.css').bytes);
  _expect(css.contains('p.figure'), 'css 有插图样式');

  print('EPUB ASSET SMOKE OK');
}

void _expect(bool ok, String what) {
  if (!ok) throw StateError('断言失败：$what');
  print('  ✓ $what');
}
