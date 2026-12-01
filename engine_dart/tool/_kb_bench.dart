// 临时探针：600KB 正文写进知识库到底卡在哪一步。
//
// 隔离运行态，不碰真实书。跑法：
//   dart run tool/_kb_bench.dart "../.runtime/probe-kb" 600
import 'dart:io';

import '../lib/src/knowledge.dart';
import '../lib/src/paths.dart';
import '../lib/src/store.dart';

void main(List<String> args) {
  final home = Directory(args.isEmpty ? '../.runtime/probe-kb' : args[0]).absolute.path;
  Paths.homeOverride = home;
  final kbSize = args.length > 1 ? (int.tryParse(args[1]) ?? 600) : 600;

  final store = ProjectStore('$home/projects');
  final book = store.get('bench') ?? store.create('bench');
  final pid = book.id;
  final kb = KnowledgeBase(store);

  // 造一份「像人写的」长文本：标题 + 段落，平均每段 80 字。
  final para = '这一段是为了压测分块与索引而写的占位内容，'
      '它需要足够长才能让每段跨过 minChunk 的门槛，同时又不能太长，'
      '否则一次只切出一块，测不出块数对索引的影响。';
  final buf = StringBuffer();
  var bytes = 0;
  var i = 0;
  final target = kbSize * 1024;
  while (bytes < target) {
    i++;
    if (i % 20 == 0) buf.write('\n## 第 $i 小节\n\n');
    buf.writeln('$para（第 $i 段）');
    if (i % 500 == 0) bytes = buf.length * 3; // 中文 UTF-8 约 3 字节/字
  }
  final text = buf.toString();
  stdout.writeln('[kb] 目标 ${kbSize}KB → 实际 ${text.length} 字 / '
      '${(text.length * 3 / 1024).toStringAsFixed(0)}KB(估)');

  final sw = Stopwatch()..start();
  final id = kb.addDoc(pid, title: '压测资料', text: text);
  final addMs = sw.elapsedMilliseconds;
  stdout.writeln('[kb] addDoc → $id  耗时 ${addMs}ms');

  sw.reset();
  final docs = kb.listDocs(pid);
  stdout.writeln('[kb] listDocs ${docs.length} 篇 耗时 ${sw.elapsedMilliseconds}ms，'
      '块数=${docs.first.chunks}');

  // 检索：每次新建实例（路由里就是这样），缓存必然失效 → 全量重建
  sw.reset();
  final hits = KnowledgeBase(store).search(pid, '分块与索引', limit: 4);
  stdout.writeln('[kb] 首次 search（含建索引）耗时 ${sw.elapsedMilliseconds}ms，命中 ${hits.length}');

  sw.reset();
  KnowledgeBase(store).search(pid, '第二次检索', limit: 4);
  stdout.writeln('[kb] 第二次 search（新实例，再建一次）耗时 ${sw.elapsedMilliseconds}ms');

  sw.reset();
  kb.updateDoc(pid, id, text: text + '\n\n补一句。');
  stdout.writeln('[kb] updateDoc 耗时 ${sw.elapsedMilliseconds}ms');

  final idx = File('${store.root}/$pid/knowledge/index.json');
  final txt = File('${store.root}/$pid/knowledge/text/$id.md');
  stdout.writeln('[kb] index.json ${(idx.lengthSync() / 1024).toStringAsFixed(1)}KB，'
      '正文 ${(txt.lengthSync() / 1024).toStringAsFixed(0)}KB');
}
