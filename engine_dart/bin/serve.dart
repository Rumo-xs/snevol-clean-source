// 单独跑一个 Dart 引擎（开发/对照用）。
//
//   dart run bin/serve.dart --port 8790 --token dev --projects <小说库目录> [--format v2] [--migrate]
//
// 握手格式与 Python 版一致（一行 JSON 到 stdout），这样启动器/脚本不用分两套：
//   {"event":"ready","port":8790,"token":"dev","version":"0.1.0","pid":1234}
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

Future<void> main(List<String> argv) async {
  var port = 0;
  var token = '';
  var format = 'v1';
  var migrate = false;
  String? projects;

  for (var i = 0; i < argv.length; i++) {
    switch (argv[i]) {
      case '--port':
        port = int.tryParse(argv[++i]) ?? 0;
      case '--token':
        token = argv[++i];
      case '--projects':
        projects = argv[++i];
      case '--format':
        format = argv[++i];
      case '--migrate':
        migrate = true;
      case '--help':
        stdout.writeln('用法：dart run bin/serve.dart [--port N] [--token T] '
            '[--projects DIR] [--format v1|v2] [--migrate]');
        return;
    }
  }

  final v1 = ProjectStore(projects ?? Paths.projects);
  StoreApi store;
  if (format == 'v2') {
    final v2 = ProjectStoreV2(v1.root);
    if (migrate) {
      final n = v2.migrateFromV1(v1);
      stderr.writeln('已把 $n 本书升级到 v2');
    }
    store = v2;
  } else {
    store = v1;
  }

  final server = EngineServer(token: token, store: store, port: port);
  await server.start();

  stdout.writeln(jsonEncode({
    'event': 'ready',
    'port': server.boundPort,
    'token': token,
    'version': engineVersion,
    'pid': pid,
    'projects': store.root,
    'format': format,
  }));
}
