// 知识库「新建保存」的最小复现：addDoc → 立刻 listDocs → 再看磁盘文件。
//
// 三层都要看，否则分不清是「没写进去」还是「写进去了但读不出来」：
//   1. addDoc 返回的 id
//   2. 紧接着 listDocs 里有没有它
//   3. index.json 里有没有它，text/ 下有没有正文文件
//
// 跑法：dart run tool/_kb_probe.dart "../.runtime/write-e2e" 6
import 'dart:convert';
import 'dart:io';

import '../lib/src/knowledge.dart';
import '../lib/src/paths.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home =
      Directory(args.isEmpty ? '../.runtime/write-e2e' : args.first).absolute.path;
  Paths.homeOverride = home;
  final pid = args.length > 1 ? args[1] : '6';

  final store = ProjectStore(Paths.projects);
  final kb = KnowledgeBase(store);
  stdout.writeln('[probe] home=$home pid=$pid');
  stdout.writeln('[probe] 知识库目录=${kb.root(pid)}');

  final before = kb.listDocs(pid);
  stdout.writeln('[probe] 新建前 ${before.length} 篇：${before.map((d) => d.id).toList()}');

  String id = '';
  try {
    id = kb.addDoc(
      pid,
      title: '探针资料 ${DateTime.now().millisecondsSinceEpoch % 100000}',
      text: '这是一段探针写入的正文。\n\n第二段，用来确认 chunk 与字数统计正常。',
      kind: 'doc',
      scope: 'global',
      tags: const ['probe'],
      always: false,
      source: 'paste',
    );
    stdout.writeln('[probe] addDoc 返回 id=$id');
  } catch (e, st) {
    stdout.writeln('[probe] ✗ addDoc 抛异常：$e');
    stdout.writeln(st.toString().split('\n').take(6).join('\n'));
    return;
  }

  final after = kb.listDocs(pid);
  stdout.writeln('[probe] 新建后 ${after.length} 篇：${after.map((d) => d.id).toList()}');
  final hit = after.where((d) => d.id == id).firstOrNull;
  stdout.writeln('[probe] 列表里能找到：${hit != null}'
      '${hit == null ? '' : '（${hit.title} / ${hit.chars} 字 / ${hit.chunks} 块）'}');

  // 磁盘：index.json 与 text/<id>.txt
  final idx = File('${kb.root(pid)}/index.json');
  stdout.writeln('[probe] index.json 存在=${idx.existsSync()}');
  if (idx.existsSync()) {
    final raw = idx.readAsStringSync();
    stdout.writeln('[probe] index.json 里含 "$id" = ${raw.contains(id)}'
        '（大小 ${raw.length} 字节）');
    final obj = jsonDecode(raw);
    if (obj is Map && obj['docs'] is List) {
      stdout.writeln('[probe] index.docs 条数 = ${(obj['docs'] as List).length}');
    }
  }
  final txt = File('${kb.root(pid)}/text/$id.txt');
  stdout.writeln('[probe] 正文文件 ${txt.path} 存在=${txt.existsSync()}');

  // 分组：空组能不能留下来
  try {
    final g = kb.createGroup(pid, '探针组');
    stdout.writeln('[probe] createGroup → ${g.isEmpty ? "(返回空)" : g}');
    final groups = kb.groupList(pid);
    stdout.writeln('[probe] groupList = $groups');
    // 再存一次文档，看空组是否被覆盖掉
    kb.addDoc(pid, title: '第二篇', text: '正文二', scope: 'global');
    stdout.writeln('[probe] 再存一篇后 groupList = ${kb.groupList(pid)}');
  } catch (e) {
    stdout.writeln('[probe] ✗ 分组异常：$e');
  }
}
