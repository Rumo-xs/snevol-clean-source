import 'dart:io';
import '../lib/src/paths.dart';
import '../lib/src/store.dart';
import '../lib/src/tools.dart';

Future<void> main() async {
  Paths.homeOverride = Directory('../.runtime/write-e2e').absolute.path;
  final store = ProjectStoreV2(Paths.projects);
  final tools = Tools(store);
  final r = await tools.execute('5', 'write_knowledge', {
    'content': '11-18 试写：把第 3 章的节奏放慢了，原因是前两章都在赶事件。',
    'title': '11-18 · 第3章节奏调整',
    'group': 'memory',
  });
  print('返回：$r');
  final g = await tools.execute('5', 'manage_knowledge_groups', {'action': 'list'});
  print('分组：$g');
  llmClose();
}

void llmClose() {}
