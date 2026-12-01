// 工具面（surface）验收。跑 `dart run bin/surface_test.dart`，不花钱、不联网。
//
// 钉的是这次架构调整的三条主张：
//   1. 导演面 = 全量 − 专项，两个子代理工具必须都在里面
//   2. 命中专项词时退回全量（**误判方向必须是安全的那一边**）
//   3. 专项工具一个都不能出现在导演面上（它们的存在理由只有"用户明说要"）
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void main() {
  final dir = Directory.systemTemp.createTempSync('surface_');
  try {
    final tools = Tools(ProjectStore(dir.path));
    final all = tools.allToolNames;
    final director = tools.directorToolNames;

    check('全量工具 >= 40 个', all.length >= 40, '${all.length}');
    check('导演面小于全量', director.length < all.length,
        '${director.length} / ${all.length}');

    // 两个子代理必须在导演面上 —— 少了它们，主 agent 就只剩打杂
    for (final t in ['write_chapter', 'write_chapters', 'plan_plot', 'plot_report']) {
      check('导演面含 $t', director.contains(t));
    }

    // 验收环 + 查证 + 落库也要在
    // 收束与长任务的三条腿：计划板、并行参谋、批量摘要。
    // 这三个不是 specs 里的一员（要动态状态），摘掉了不会报错，只会变慢变笨 ——
    // 所以必须有测试钉住。
    for (final t in ['review_prose', 'read_chapter', 'search_text', 'scaffold_book',
      'set_chapter_plan', 'remember_preference',
      'update_plan', 'delegate', 'digest_chapters']) {
      check('导演面含 $t', director.contains(t));
    }

    // 专项一个都不许在
    for (final t in specialtyTools) {
      check('导演面不含 $t', !director.contains(t));
    }

    // 命中专项词 → 退回全量（null）
    for (final q in [
      '把第一章做成有声书',
      '给主角配个音色',
      '帮我生成一张插图',
      '这段话全角改半角',
    ]) {
      check('命中「$q」→ 全量', tools.surfaceFor(q) == null);
    }

    // 普通创作指令 → 导演面
    for (final q in [
      '写第三章',
      '剧情太平了，重排一下',
      '第三章那个配角叫什么',
      '这书节奏有没有问题',
    ]) {
      final s = tools.surfaceFor(q);
      check('「$q」→ 导演面', s != null && s.length == director.length,
          s == null ? 'null' : '${s.length}');
    }

    // 导演面只允许一个"不在 specs 里"的例外：计划板（agent.dart 的 _planSpec，
    // 要带动态状态所以单独注入）。别的工具名不许凭空冒出来。
    const builtin = {'update_plan', 'delegate', 'digest_chapters'};
    final ghost = director.difference(all).difference(builtin);
    check('导演面没有不存在的工具', ghost.isEmpty, ghost.join(','));
  } finally {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  // 报一下这次省了多少 —— 工具面是**每步都要重发**的东西，省下来的是 O(N)。
  if (_fails.isEmpty) {
    print('schema 字符：全量与导演面对比见 `dart run bin/surface_test.dart -v`。');
  }
  if (_fails.isEmpty && Platform.environment['SURFACE_V'] == '1') {
    final dir = Directory.systemTemp.createTempSync('surface_v_');
    final tools = Tools(ProjectStore(dir.path));
    final d = tools.directorToolNames;
    final allChars = jsonEncode(tools.schemaList).length;
    final dirChars = jsonEncode([
      for (final t in tools.schemaList)
        if (d.contains('${(t['function'] as Map?)?['name'] ?? ''}')) t
    ]).length;
    print('schema：全量 $allChars 字符 → 导演面 $dirChars 字符'
        '（省 ${((1 - dirChars / allChars) * 100).toStringAsFixed(1)}%）');
    dir.deleteSync(recursive: true);
  }

  if (_fails.isEmpty) {
    print('工具面：$_pass/$_pass 通过');
    exit(0);
  }
  print('工具面：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
