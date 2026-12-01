// 从快照恢复章节。只做一件事：把某个 stamp 写回正文，并给当前（坏的）版本留档。
//
// 跑法：dart run tool/_restore_chapter.dart "../.runtime" 6 ch001 20261117-230831-829
import 'dart:io';

import '../lib/src/paths.dart';
import '../lib/src/store.dart';

Future<void> main(List<String> args) async {
  final home = Directory(args.isEmpty ? '../.runtime' : args[0]).absolute.path;
  Paths.homeOverride = home;
  // 界面启动引擎时把小说库指向仓库根下的 project/，不是 .runtime/projects。
  // 不显式指过来，这里会去一个空目录里找书，然后报「快照不存在」。
  Paths.projectsOverride = Directory('../project').absolute.path;
  final pid = args.length > 1 ? args[1] : '';
  final cid = args.length > 2 ? args[2] : '';
  final stamp = args.length > 3 ? args[3] : '';
  if (pid.isEmpty || cid.isEmpty || stamp.isEmpty) {
    stderr.writeln('用法：dart run tool/_restore_chapter.dart <home> <pid> <cid> <stamp>');
    exit(2);
  }

  // 这本书是 v2（book.json），v1 的 ProjectStore 只认 project.json，会报「项目不存在」
  final store = ProjectStoreV2(Paths.projects);
  final before = store.readChapter(pid, cid).length;
  final ok = store.restore(pid, cid, stamp);
  final after = store.readChapter(pid, cid).length;
  stdout.writeln('$cid 恢复 $stamp → ${ok ? '成功' : '失败（快照不存在）'}'
      '  字数 $before → $after');
}
