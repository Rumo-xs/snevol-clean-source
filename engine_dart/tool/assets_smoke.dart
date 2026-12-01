import 'dart:convert';
import 'dart:io';
import 'package:snevol_engine/snevol_engine.dart';

Future<void> main() async {
  final root = Directory('${Directory.current.path}/.assets-smoke');
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);
  Paths.homeOverride = '${root.path}/home';
  Paths.projectsOverride = '${root.path}/projects';
  Paths.ensureDirs();

  const ffmpegExe = 'D:/agame/ffmpeg-n9.0-latest-win64-gpl-9.0/bin/ffmpeg.exe';
  if (!File(ffmpegExe).existsSync()) throw StateError('需要 ffmpeg 造测试图');
  saveFfmpegPath(ffmpeg: ffmpegExe);
  final ff = locateFfmpeg(refresh: true);
  final img1 = '${root.path}/a.png';
  final img2 = '${root.path}/b.jpg';
  for (final (path, color) in [(img1, '0xB03A2E'), (img2, '0x2E5B8A')]) {
    final r = await Process.run(ff.ffmpeg, [
      '-y', '-f', 'lavfi', '-i', 'color=c=$color:s=600x800', '-frames:v', '1', path,
    ]);
    if (r.exitCode != 0) throw StateError('造图失败：${r.stderr}');
  }

  final store = ProjectStoreV2('${root.path}/projects');
  final p = store.create('封面测试');
  final assets = BookAssets(store);

  _expect(assets.coverPath(p.id).isEmpty, '新书没有封面');
  final cover = assets.setCover(p.id, img1);
  _expect(File(cover).existsSync(), '封面已复制进书目录：$cover');
  _expect(assets.coverPath(p.id) == cover, '能扫到 cover.*');

  final a = assets.addImage(p.id, img1, title: '插图一', tags: ['场景']);
  final b = assets.addImage(p.id, img2, title: '插图二');
  _expect('${a['id']}' == 'img001', '图片 id 递增：${a['id']}');
  _expect('${b['id']}' == 'img002', '第二张 img002');
  _expect(File('${a['path']}').existsSync(), '图片文件已落盘');
  final idx = File('${root.path}/projects/${p.id}/images/index.json');
  _expect(idx.existsSync(), 'index.json 已写入');
  final parsed = jsonDecode(idx.readAsStringSync()) as Map;
  _expect((parsed['images'] as List).length == 2, '索引里 2 条');

  _expect(assets.images(p.id).length == 2, '列表返回 2 张');

  final asCover = assets.setCoverFromImage(p.id, 'img002');
  _expect(File(asCover).existsSync() && asCover.endsWith('cover.jpg'),
      '用库里第二张设封面（扩展名跟随原图）');

  _expect(assets.removeImage(p.id, 'img001'), '删除 img001');
  _expect(assets.images(p.id).length == 1, '只剩 1 张');
  _expect(assets.removeImage(p.id, 'img001') == false, '重复删除返回 false');

  _expect(assets.removeCover(p.id), '移除封面');
  _expect(assets.coverPath(p.id).isEmpty, '移除后扫不到封面');

  print('\n目录树：');
  for (final f in Directory('${root.path}/projects/${p.id}')
      .listSync(recursive: true)
      .whereType<File>()) {
    print('  ${f.path.replaceFirst(root.path, '')}');
  }
  print('ASSETS SMOKE OK');
}

void _expect(bool ok, String what) {
  if (!ok) throw StateError('断言失败：$what');
  print('  ✓ $what');
}
