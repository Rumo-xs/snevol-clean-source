// 提示词仓库自检：`dart run bin/prompttest.dart`
//
// 这一版有意思的地方是：**没有了内置兜底**。
// 源码里不再留任何提示词副本，所以「文件缺了怎么办」不再有第二条路 ——
// 必须抛一个能让人立刻去修的错误，而不是拿旧文本继续跑。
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

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

/// 期望抛 PromptMissing，并把 key 带出来。
void throwsMissing(String name, void Function() fn, String wantKey) {
  try {
    fn();
    check(name, false, '没有抛异常');
  } on PromptMissing catch (e) {
    check(name, e.key == wantKey, 'key=${e.key}');
    check('$name/错误信息里带目录', e.toString().contains(e.dir), '$e');
  } catch (e) {
    check(name, false, '抛了别的：$e');
  }
}

void main() {
  final tmp = Directory.systemTemp.createTempSync('snevol-prompt-');
  final dir = tmp.path.replaceAll('\\', '/');

  try {
    // ---------------- 1. 没有目录：必须抛，不能静默用副本
    final none = PromptStore(dir: '$dir/does-not-exist');
    throwsMissing('没有目录就抛', () => none.get('sys.agent'), 'sys.agent');
    check('missing() 把必需的都列出来',
        none.missing().contains('sys.agent') && none.missing().length > 5,
        '${none.missing()}');

    // ---------------- 2. 正常读 + 插值
    Directory('$dir/zh').createSync(recursive: true);
    File('$dir/zh/a.json').writeAsStringSync(jsonEncode({
      'version': 1,
      'slots': {
        'sys.agent': '文件里的 agent',
        'usr.auto.cast': '人物：{{premise}}',
      }
    }));
    final ps = PromptStore(dir: '$dir/zh');
    eq('读到文件里的值', ps.get('sys.agent'), '文件里的 agent');
    throwsMissing('文件里没有的 slot 也抛', () => ps.get('sys.task.write'), 'sys.task.write');
    eq('fill 替换占位符', ps.fill('usr.auto.cast', {'premise': '旧宅。'}), '人物：旧宅。');
    eq('没传的占位符原样留着', ps.fill('usr.auto.cast', {}), '人物：{{premise}}');

    // ---------------- 3. 热重载
    File('$dir/zh/a.json').writeAsStringSync(jsonEncode({
      'slots': {'sys.agent': '改过的 agent'}
    }));
    ps.invalidate();
    eq('改完文件就生效（不用重编译）', ps.get('sys.agent'), '改过的 agent');

    // ---------------- 4. 坏 JSON：它负责的 slot 变缺失，别的文件不受影响
    File('$dir/zh/d.json').writeAsStringSync(jsonEncode({
      'slots': {'sys.task.analyze': '审阅提示'}
    }));
    ps.invalidate();
    eq('好文件里的 slot 能取到', ps.get('sys.task.analyze'), '审阅提示');

    File('$dir/zh/d.json').writeAsStringSync('{ 这不是 JSON ');
    File('$dir/zh/c.json').writeAsStringSync(jsonEncode({
      'slots': {'sys.task.write': '另一个文件里的话'}
    }));
    ps.invalidate();
    eq('同一批里好文件照读', ps.get('sys.task.write'), '另一个文件里的话');
    throwsMissing('坏文件负责的 slot 表现为缺失', () => ps.get('sys.task.analyze'),
        'sys.task.analyze');

    // ---------------- 5. 写成空串 = 缺失（不是"用空提示词凑合"）
    File('$dir/zh/c.json').writeAsStringSync(jsonEncode({
      'slots': {'sys.task.write': '   '}
    }));
    ps.invalidate();
    throwsMissing('空 slot 算缺失', () => ps.get('sys.task.write'), 'sys.task.write');

    // ---------------- 6. 真实目录
    final real = PromptStore(dir: Paths.dartPromptsDir);
    final miss = real.missing();
    check('真实目录里必需 slot 一个不缺', miss.isEmpty, '缺：$miss');
    for (final k in PromptStore.required) {
      check('真实目录能取到 $k', real.get(k).trim().isNotEmpty);
    }
    check('真实目录确实读了文件（不是靠兜底）',
        real.loadedKeys.length >= PromptStore.required.length,
        '${real.loadedKeys.length} 个');
    check('提示词里不该残留未填的占位符',
        !real.get('sys.agent').contains('{{'), real.get('sys.agent'));

    stdout.writeln('提示词目录：${Paths.dartPromptsDir}');
    stdout.writeln(
        '已加载 ${real.loadedKeys.length} 个 slot：${real.loadedKeys.take(8).join(', ')}…');
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 忽略
    }
  }

  if (_fails.isEmpty) {
    stdout.writeln('提示词仓库 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
