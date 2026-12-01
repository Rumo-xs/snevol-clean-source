/// 骨架工具探针：不连模型，直接喂一份骨架，看落库结果。
///
///   dart run tool/scaffold_probe.dart
library;

import 'dart:io';

import '../lib/src/knowledge.dart';
import '../lib/src/paths.dart';
import '../lib/src/scaffold.dart';
import '../lib/src/store.dart';

void main() {
  final tmp = Directory('${Directory.systemTemp.path}/snevol_scaffold_probe')
    ..createSync(recursive: true);
  Paths.assetsRoot ??= '${Directory.current.path}/../engine';
  final store = ProjectStoreV2('${tmp.path}/projects');
  final p = store.create('骨架探针');
  final kb = KnowledgeBase(store);
  print('初始：章节 ${store.get(p.id)!.chapters.length}，'
      '骨架=${hasSkeleton(store, p.id)}');

  final report = scaffoldBook(store, p.id, {
    'logline': '一个被逐出家门的庶子，靠一手好厨艺在京城翻了身',
    'genre': '古代言情',
    'audience': '女频',
    'themes': ['翻身', '示弱藏锋'],
    'outline': '第一卷：寄居陆府，靠一碗汤立住脚。\n第二卷：入宫做御膳，撞见生母旧案。',
    'characters': [
      {'name': '陆青禾', 'role': '主角', 'want': '拿回母亲的嫁妆', 'flaw': '太能忍', 'voice': '短句，少形容词', 'relations': '陆府庶女'},
      {'name': '沈砚', 'role': '男主', 'want': '查清军粮案', 'flaw': '不信人', 'voice': '话少，反问多', 'relations': '锦衣卫'},
    ],
    'chapters': [
      {'no': 1, 'title': '一碗汤', 'summary': '青禾端汤进正厅，被嫡姐泼了一身。',
        'cast': ['陆青禾', '沈砚'], 'time': '开篇第 1 天 · 午', 'place': '陆府正厅',
        'purpose': '让女主第一次被看见'},
      {'no': 2, 'title': '沈大人', 'summary': '沈砚点破汤里少了一味药，青禾被记住。',
        'cast': ['陆青禾', '沈砚'], 'time': '第 3 天 · 傍晚', 'place': '陆府西跨院',
        'purpose': '男女主第一次单独说话'},
      {'no': 3, 'title': '西跨院', 'summary': '嫡母把青禾赶到柴房，她翻出母亲的旧箱。',
        'cast': ['陆青禾'], 'time': '第 5 天 · 夜', 'place': '柴房',
        'purpose': '埋下嫁妆伏笔'},
    ],
    'debts': [
      {'name': '母亲的旧箱', 'plant': 'ch003', 'due': 'ch012', 'note': '箱底有半张盐引'},
    ],
    'states': [
      {'name': '陆青禾', 'status': '寄居庶女，被禁足', 'location': '陆府柴房'},
      {'name': '沈砚', 'status': '暗中查案', 'location': '京城'},
    ],
  });

  print('\n$report\n');
  final book = store.get(p.id)!;
  print('章节：${[for (final c in book.chapters) '${c.id}/${c.title}/${c.cast.length}人/${c.place}']}');
  print('角色：${[for (final c in book.characters) '${c.id}/${c.name}/${c.role}']}');
  print('伏笔：${[for (final d in book.debts) '${d.id}/${d.name}→${d.due}']}');
  print('骨架判定：${hasSkeleton(store, p.id)}');
  print('\n知识库：');
  for (final d in kb.listDocs(p.id)) {
    print('  ${d.id} [${d.group}] ${d.title} ${d.chars}字');
  }
  final bp = kb.listDocs(p.id).firstWhere((d) => d.title == blueprintDocTitle);
  print('\n--- 章节蓝图 ---\n${kb.readText(p.id, bp.id)}');

  // 再跑一次：应当全部「更新」而不是新建
  final again = scaffoldBook(store, p.id, {
    'logline': '同上（改版）',
    'chapters': [
      {'no': 1, 'title': '一碗汤（改）', 'summary': '改了摘要', 'cast': ['陆青禾']},
    ],
  });
  print('\n重入结果：\n$again');
  print('章节数仍是 ${store.get(p.id)!.chapters.length}，'
      '文档数仍是 ${kb.listDocs(p.id).length}');
}
