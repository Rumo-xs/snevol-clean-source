// 用 Dart 侧建一份「固定内容」的书，供 tools/parity_store.py 与 Python 版逐字节比对。
//
// 用法：dart run bin/mkfixture.dart <小说库根目录>
// 内容必须与 Python 侧脚本里的完全一致，否则 diff 没有意义。
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

void main(List<String> args) {
  if (args.isEmpty) {
    stderr.writeln('用法：dart run bin/mkfixture.dart <目录>');
    exit(2);
  }
  final store = ProjectStore(args.first);

  final p = store.create('归墟', premise: '一个人回到旧宅。', genre: '悬疑');
  final ch1 = store.addChapter(p.id, '第一章 起点');
  final ch2 = store.addChapter(p.id, '第二章 门后');
  store.writeChapter(p.id, ch1.id, '他推开门，屋里没有人。窗外的雨下了一整夜。');
  store.writeChapter(p.id, ch2.id, '门后是一条往下的楼梯，扶手上落满灰。');

  // 角色 / 事实 / 伏笔 / 卷 / 章节计划：覆盖每一类字段，比对才够严
  final project = store.get(p.id)!;
  project.characters.add(Character(
    id: 'c1',
    name: '沈砚',
    role: '主角',
    desc: '沉默记仇',
    speech: '短句，少用形容词',
    firstChapter: 'ch001',
    status: '在旧宅',
    location: '归墟',
  ));
  project.facts.add(Fact(
    key: '沈砚.疤.来源',
    value: '学校东门报刊亭的玻璃',
    chapter: 'ch001',
    quote: '手腕上有一道旧疤',
    entity: '沈砚',
  ));
  project.debts.add(Debt(id: 'd001', name: '手腕的疤', planted: 'ch001', due: 'ch003'));
  project.volumes.add(Volume(index: 1, title: '第一卷 归墟', summary: '开局'));
  project.chapter('ch002')!
    ..pov = 'c1'
    ..summary = '他下了楼梯'
    ..beats = <String>['推开门', '看见楼梯']
    ..cast = <String>['c1']
    ..scenes = [
      Scene(id: 's1', location: '旧宅', time: '夜', present: <String>['c1'], intent: '探路'),
    ];
  project.styleProfile = '冷硬';
  project.factsTried.add('ch001');
  store.save(project);

  stdout.writeln('${p.id}\t${ch1.id}\t${ch2.id}');
}
