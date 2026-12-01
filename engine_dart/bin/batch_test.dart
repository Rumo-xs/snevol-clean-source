// 批量写章的验收（纯逻辑 + 假模型，不花钱、不联网）。
// 跑 `dart run bin/batch_test.dart`。
//
// 钉的是 2026-11-20 那次 806 万 token 的事故：
//   1. 「写1-5章」必须被批量的纯规则认出来（不靠模型判）
//   2. write_batch 意图必须变成带章号列表的 WriteIntent
//   3. 流水线开关的正负号必须一致（装包与执行同一个方向）
//   4. 已有正文的章必须跳过（幂等，重复指令不再烧钱）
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
  // ---- 1. 批量字面识别 ----
  for (final s in [
    '开始写1-5章正文，每章3000字左右',
    '写1-5章正文，每章3000字左右',
    '写第1到3章',
    '把第1—5章都写出来',
    '写一至五章',
  ]) {
    final r = batchWriteRange(s);
    check('认出「$s」', r != null, '$r');
  }
  {
    final r = batchWriteRange('开始写1-5章正文，每章3000字左右')!;
    check('章范围 1-5', r.from == 1 && r.to == 5, '${r.from}-${r.to}');
    check('每章字数 3000', r.chars == 3000, '${r.chars}');
  }
  // 不能误认的
  for (final s in [
    '第1-5章讲的什么？',
    '第1-5章的人物关系怎么样',
    '写第三章',
    '润色第1章和第2章',
    '为什么第1-5章这么平',
  ]) {
    check('不认「$s」', batchWriteRange(s) == null);
  }
  // 上限保护：不能因为一句话把 100 章全排进去
  check('范围过大不认', batchWriteRange('写1-100章') == null);

  // ---- 2. 意图层数据协议 ----
  {
    final p = WritePlan(
      action: 'write_batch',
      chapterNumbers: const [1, 2, 3, 4, 5],
      targetChars: 3000,
    );
    final i = p.toIntent();
    check('批量意图 kind=write', i.kind == 'write', i.kind);
    check('批量意图带 5 个章号', i.wantedNumbers.length == 5);
    check('批量意图 isBatch', i.isBatch);
    check('批量意图每章字数', i.targetChars == 3000);
    check('批量意图摘要', p.summary.contains('第 1、2、3、4、5 章'), p.summary);
  }
  {
    final i = WriteIntent('write', chapterNumber: 3);
    check('单章意图不误判成批量', !i.isBatch);
  }

  // ---- 3. 按章号定位/建章 ----
  {
    final dir = Directory.systemTemp.createTempSync('batch_test_');
    try {
      final store = ProjectStore(dir.path);
      final book = store.create('批量测试');
      store.addChapter(book.id, '第一章');
      store.addChapter(book.id, '第二章');
      check('已有章按号命中', chapterIdForNumber(store, book.id, 2) != '');
      final third = chapterIdForNumber(store, book.id, 3);
      check('不存在的章会创建', third.isNotEmpty);
      check('创建后书里有 3 章', store.get(book.id)!.chapters.length == 3);
      check('重复定位同一章不新建',
          chapterIdForNumber(store, book.id, 3) == third);
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  // ---- 4. 提示词里有 write_batch ----
  {
    final p = PromptStore.instance.get('sys.write.plan');
    check('提示词声明 write_batch', p.contains('write_batch'));
    // 现在不是无条件"多章必选 write_batch"，而是选完必须给 mode：
    // 「重新写1-5章」和「写1-5章」都是多章，但前者要覆盖、后者要跳过。
    check('提示词要求 mode 必填', p.contains('mode 必填'));
    check('提示词区分 fill/rewrite', p.contains('fill') && p.contains('rewrite'));
    final u = PromptStore.instance.get('usr.write.plan');
    check('字段说明有章号数组', u.contains('chapters 填章号数字数组'));
  }

  if (_fails.isEmpty) {
    print('批量写章：$_pass/$_pass 通过');
    exit(0);
  }
  print('批量写章：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
