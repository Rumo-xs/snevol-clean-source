/// 书的两类图片资源：封面与插图库。
///
/// 都放在书目录里（`<书>/cover.png`、`<书>/images/`），和书一起拷走就完整 ——
/// 这是整个项目一直在守的规矩：一本书就是一个能带走的目录。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'store_api.dart';

/// 允许的图片扩展名。不引图像解码：这一层只负责存取，
/// 尺寸/缩略图交给界面（Flutter 自带解码器）。
const List<String> imageExts = ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'];

const int maxImageBytes = 30 * 1024 * 1024;

class BookAssets {
  BookAssets(this.store);

  final StoreApi store;

  String bookDir(String pid) => joinPath([store.root, pid]);

  String imagesDir(String pid) => joinPath([bookDir(pid), 'images']);

  String indexFile(String pid) => joinPath([imagesDir(pid), 'index.json']);

  /// 封面：扫 `cover.*`。返回绝对路径，没有就空串。
  ///
  /// 不把文件名写进 book.json：用户可能直接把一张 cover.jpg 丢进书目录，
  /// 那种情况也该被认出来 —— 能扫到就算有。
  String coverPath(String pid) {
    for (final ext in imageExts) {
      final f = File(joinPath([bookDir(pid), 'cover.$ext']));
      if (f.existsSync()) return f.path;
    }
    return '';
  }

  /// 用一张本地图片当封面。复制进来，不引用原路径。
  String setCover(String pid, String srcPath) {
    final src = _check(srcPath);
    final ext = _ext(srcPath);
    final dir = Directory(bookDir(pid))..createSync(recursive: true);
    // 先清掉旧封面，避免 cover.png 与 cover.jpg 并存时读到旧的那张
    removeCover(pid);
    final target = joinPath([dir.path, 'cover.$ext']);
    src.copySync(target);
    return target;
  }

  bool removeCover(String pid) {
    var removed = false;
    for (final ext in imageExts) {
      final f = File(joinPath([bookDir(pid), 'cover.$ext']));
      if (f.existsSync()) {
        try {
          f.deleteSync();
          removed = true;
        } catch (_) {}
      }
    }
    return removed;
  }

  // ---------------- 图片库 ----------------

  List<Map<String, Object?>> images(String pid) {
    final data = _readIndex(pid);
    final out = <Map<String, Object?>>[];
    for (final row in data) {
      final file = '${row['file'] ?? ''}';
      if (file.isEmpty) continue;
      final path = joinPath([imagesDir(pid), file]);
      if (!File(path).existsSync()) continue;
      out.add({...row, 'path': path});
    }
    return out;
  }

  Map<String, Object?> addImage(
    String pid,
    String srcPath, {
    String title = '',
    List<String> tags = const [],
  }) {
    final src = _check(srcPath);
    final ext = _ext(srcPath);
    final dir = Directory(imagesDir(pid))..createSync(recursive: true);
    final rows = _readIndex(pid);
    final id = _nextId(rows);
    final file = '$id.$ext';
    src.copySync(joinPath([dir.path, file]));
    final row = <String, Object?>{
      'id': id,
      'file': file,
      'title': title.trim().isEmpty ? id : title.trim(),
      'tags': tags,
      'created': DateTime.now().millisecondsSinceEpoch,
      'width': 0,
      'height': 0,
    };
    rows.add(row);
    _writeIndex(pid, rows);
    return {...row, 'path': joinPath([dir.path, file])};
  }

  bool removeImage(String pid, String id) {
    final rows = _readIndex(pid);
    final hit = rows.where((r) => '${r['id']}' == id).toList();
    if (hit.isEmpty) return false;
    final path = joinPath([imagesDir(pid), '${hit.first['file']}']);
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
    _writeIndex(pid, [
      for (final r in rows)
        if ('${r['id']}' != id) r
    ]);
    return true;
  }

  bool renameImage(String pid, String id, {String? title, List<String>? tags}) {
    final rows = _readIndex(pid);
    var hit = false;
    for (final r in rows) {
      if ('${r['id']}' != id) continue;
      if (title != null) r['title'] = title.trim();
      if (tags != null) r['tags'] = tags;
      hit = true;
    }
    if (hit) _writeIndex(pid, rows);
    return hit;
  }

  /// 把库里某张图设成封面。
  String setCoverFromImage(String pid, String id) {
    final hit = images(pid).where((r) => '${r['id']}' == id).toList();
    if (hit.isEmpty) throw ArgumentError('没有这张图：$id');
    return setCover(pid, '${hit.first['path']}');
  }

  // ---------------- 内部 ----------------

  File _check(String path) {
    final f = File(path);
    if (!f.existsSync()) throw ArgumentError('找不到这个文件：$path');
    final ext = _ext(path);
    if (!imageExts.contains(ext)) {
      throw ArgumentError('只支持 ${imageExts.join(" / ")}');
    }
    final size = f.lengthSync();
    if (size > maxImageBytes) {
      throw ArgumentError('图片太大了（${(size / 1048576).toStringAsFixed(1)} MB），请控制在 30 MB 内');
    }
    if (size == 0) throw ArgumentError('这个文件是空的');
    return f;
  }

  String _ext(String path) {
    final name = path.replaceAll('\\', '/').split('/').last;
    final i = name.lastIndexOf('.');
    if (i <= 0) throw ArgumentError('文件没有扩展名，无法判断格式');
    return name.substring(i + 1).toLowerCase();
  }

  String _nextId(List<Map<String, Object?>> rows) {
    var max = 0;
    for (final r in rows) {
      final m = RegExp(r'^img(\d+)$').firstMatch('${r['id']}');
      if (m == null) continue;
      final n = int.tryParse(m.group(1)!) ?? 0;
      if (n > max) max = n;
    }
    return 'img${(max + 1).toString().padLeft(3, '0')}';
  }

  List<Map<String, Object?>> _readIndex(String pid) {
    final f = File(indexFile(pid));
    if (!f.existsSync()) return [];
    try {
      final data = jsonDecode(f.readAsStringSync());
      if (data is! Map) return [];
      final list = (data['images'] as List?) ?? const [];
      return [
        for (final e in list)
          if (e is Map) e.cast<String, Object?>()
      ];
    } catch (_) {
      // 索引坏了不该让图片库打不开：图片文件还在，重新扫一遍即可
      return _rebuild(pid);
    }
  }

  /// 从目录里重建索引。图片是本体，索引只是元数据。
  List<Map<String, Object?>> _rebuild(String pid) {
    final dir = Directory(imagesDir(pid));
    if (!dir.existsSync()) return [];
    final out = <Map<String, Object?>>[];
    for (final f in dir.listSync().whereType<File>()) {
      final name = f.path.replaceAll('\\', '/').split('/').last;
      final dot = name.lastIndexOf('.');
      if (dot <= 0) continue;
      final ext = name.substring(dot + 1).toLowerCase();
      if (!imageExts.contains(ext)) continue;
      final id = name.substring(0, dot);
      out.add({
        'id': id,
        'file': name,
        'title': id,
        'tags': const <String>[],
        'created': f.statSync().modified.millisecondsSinceEpoch,
        'width': 0,
        'height': 0,
      });
    }
    out.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
    _writeIndex(pid, out);
    return out;
  }

  void _writeIndex(String pid, List<Map<String, Object?>> rows) {
    final f = File(indexFile(pid));
    Directory(f.parent.path).createSync(recursive: true);
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({'images': rows}),
        flush: true);
    tmp.renameSync(f.path);
  }
}
