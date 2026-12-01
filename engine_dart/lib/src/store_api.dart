/// 存储层的接口。两个实现：v1（单文件 project.json）与 v2（拆文件 + 追加日志）。
///
/// 为什么要抽这一层：重构期必须能**同一个引擎跑两种格式**做 A/B ——
/// 老库在 v1 上继续用，新库走 v2，界面对两者无感。也方便把 v1 只留作迁移来源。
library;

import 'models.dart';

abstract class StoreApi {
  String get root;

  // 书
  Project create(String title, {String premise, String genre});
  List<Project> listProjects();
  Project? get(String pid);
  void save(Project project);
  void repairIds();

  // 章节
  Chapter addChapter(String pid, String title, {int volume});
  String readChapter(String pid, String cid);
  Chapter writeChapter(String pid, String cid, String text);
  bool deleteChapter(String pid, String cid);
  void setSummary(String pid, String cid, String summary);
  Map<String, Object?> transformChapters(String pid, (String, int) Function(String) fn);

  /// 追加事实 / 状态轨迹。**只该由记忆回落（absorb）调用** ——
  /// 谁改的事实，谁负责登记，别在别处偷偷写。
  void appendFacts(String pid, Iterable<Fact> facts);
  void appendStates(String pid, Iterable<CharState> states);

  // 快照
  String snapshot(String pid, String cid);
  List<Map<String, Object?>> listSnapshots(String pid, String cid);
  bool restore(String pid, String cid, String stamp);
}
