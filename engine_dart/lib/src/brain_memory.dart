part of 'brain.dart';

extension BrainMemory on BrainStore {
  /// agent 显式提交一条经验 / 偏好 / 教训。append-only，按 title 取最新。
  String commit(String pid,
      {required String kind, required String title, required String content}) {
    final k = const {'experience', 'preference', 'lesson', 'fact'}.contains(kind)
        ? kind
        : 'experience';
    final id = 'b${DateTime.now().microsecondsSinceEpoch}';
    _append(entriesOf(pid), jsonEncode({
      'id': id,
      'at': DateTime.now().millisecondsSinceEpoch,
      'actor': actor,
      'kind': k,
      'title': _clip(title, 80),
      'content': _clip(content, 1200),
    }));
    return '已记住（$k）：$title → novel://$pid/agent/$k';
  }

  /// 一轮结束：归档会话 + 抽取偏好候选。**候选不自动生效**，等用户/agent 确认。
  int archive(
    String pid, {
    required String turnId,
    required String instruction,
    required String answer,
    required String error,
    String model = '',
    List<String> tools = const [],
    int inTokens = 0,
    int outTokens = 0,
  }) {
    final safe = turnId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final f = File(joinPath([dirOf(pid), 'sessions', '$safe.md']));
    f.parent.createSync(recursive: true);
    f.writeAsStringSync([
      '# $turnId',
      '',
      '- 模型：$model｜输入 $inTokens / 输出 $outTokens',
      '- 工具：${tools.join(' → ')}',
      '- 结果：${error.isEmpty ? '完成' : error}',
      '',
      '## 用户',
      instruction,
      '',
      '## Agent',
      answer,
    ].join('\n'), flush: true);
    final candidates = <String>[];
    final marks = RegExp(r'以后|每次|别再|不要|必须|记住|不许|一律');
    for (final s in instruction.split(RegExp(r'[。！？\n]'))) {
      final t = s.trim();
      if (t.length >= 4 && t.length <= 160 && marks.hasMatch(t)) candidates.add(t);
    }
    for (final t in candidates) {
      _append(inboxOf(pid), jsonEncode({
        'at': DateTime.now().millisecondsSinceEpoch,
        'turn': turnId,
        'text': t,
        'confirmed': false,
      }));
    }
    return candidates.length;
  }
}
