// 复现「运行莫名停止」：起进程内引擎，真发一次 agent 请求，打印每一帧。
//
// 跑法：dart run tool/_stop_repro.dart
//
// 判据：流结束时，要么有 final/error/stopped，要么就是**静默 close** ——
// 后者正是用户看到「莫名停止」的形态。这个探针把它变成可读的帧序列。
import 'dart:io';

import '../lib/src/http_api.dart' show EngineServer, LocalEngine;
import '../lib/src/paths.dart';
import '../lib/src/store.dart';

Future<void> main() async {
  final repo = Directory.current.path.replaceAll('\\', '/');
  final root = repo.endsWith('/engine_dart')
      ? repo.substring(0, repo.length - '/engine_dart'.length)
      : repo;
  Paths.homeOverride = '$root/.runtime';
  Paths.projectsOverride = '$root/project';
  Paths.assetsRoot = '$root/engine';
  Paths.ensureDirs();

  final store = ProjectStoreV2(Paths.projects);
  final server = EngineServer(token: '', store: store, autoStartJethub: false);
  final engine = LocalEngine(server);

  // 找一本有章节的书
  final projects = store.listProjects();
  if (projects.isEmpty) {
    print('没有书，先建一本再跑');
    exit(2);
  }
  final book = projects.first;
  print('书：${book.title}（${book.id}）章数 ${book.chapters.length}');

  final frames = <Map<String, Object?>>[];
  print('--- 发请求');
  try {
    await for (final f in engine.stream('POST', '/v1/agent/run', body: {
      'project_id': book.id,
      'instruction': '语言风格得改，要平时，像网络爽文一样，不要太压抑，重新写1到五章，不要偷懒',
      'model': '',
      'chapter_id': '',
    })) {
      frames.add(f);
      final t = '${f['type']}';
      final brief = switch (t) {
        'thinking' => 'step=${f['step']}',
        'route' => '${f['hint']}',
        'error' => '${f['message']}',
        'final' => 'len=${'${f['content'] ?? ''}'.length}',
        'stopped' => '${f['reason']}',
        'sub_note' => '${f['content']}',
        _ => '',
      };
      print('  [$t] $brief');
    }
  } catch (e, st) {
    print('  !! 流抛出异常：$e');
    print('     ${st.toString().split('\n').take(4).join('\n     ')}');
  }

  final types = frames.map((f) => '${f['type']}').toList();
  final hasEnd = types.any((t) => t == 'final' || t == 'error' || t == 'stopped');
  print('--- 共 ${frames.length} 帧：${types.join(', ')}');
  print(hasEnd ? '✓ 有终止事件' : '✗ 静默 close（用户看到的就是"莫名停止"）');

  // 台账也要一致
  final job = server.jobStore.active(book.id);
  final last = server.jobStore.list(book.id).firstOrNull;
  print('台账：status=${last?.status} error=${last?.error} stop=${last?.stop}');
  print(job == null ? '（没有 active 残留）' : '（还有 active 残留，异常）');
  exit(hasEnd ? 0 : 3);
}
