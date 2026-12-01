// 一次性把小说库从 v1（单文件 project.json）升级到 v2（拆文件 + 追加日志）。
//
//   dart run bin/migrate.dart --projects <小说库目录> [--dry]
//
// 幂等：已经有 book.json 的书跳过。原 project.json 改名留档（.v1.bak），不删。
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

void main(List<String> argv) {
  String? projects;
  var dry = false;
  for (var i = 0; i < argv.length; i++) {
    switch (argv[i]) {
      case '--projects':
        projects = argv[++i];
      case '--dry':
        dry = true;
      case '--help':
        stdout.writeln('用法：dart run bin/migrate.dart --projects DIR [--dry]');
        return;
    }
  }
  final root = projects ?? Paths.projects;
  if (!Directory(root).existsSync()) {
    stderr.writeln('目录不存在：$root');
    exit(2);
  }

  final v1 = ProjectStore(root);
  final v2 = ProjectStoreV2(root);
  if (dry) {
    final pending = Directory(root)
        .listSync()
        .whereType<Directory>()
        .where((d) =>
            File('${d.path}/project.json').existsSync() &&
            !File('${d.path}/book.json').existsSync())
        .map((d) => d.path.replaceAll('\\', '/').split('/').last)
        .toList();
    stdout.writeln('待升级 ${pending.length} 本：${pending.take(20).join('、')}');
    return;
  }

  final n = v2.migrateFromV1(v1);
  stdout.writeln('已升级 $n 本 → v2（原 project.json 保留为 .v1.bak）');
}
