part of 'brain.dart';

extension BrainIndex on BrainStore {
  /// 从既有账本重建整棵树。O(账本行数)，无网络无模型调用。
  List<BrainNode> nodes(String pid) {
    final leaves = <BrainNode>[];
    final kb = KnowledgeBase(store);
    for (final d in kb.listDocs(pid)) {
      if (!d.enabled) continue;
      final text = kb.readText(pid, d.id);
      final heads = RegExp(r'^#{1,4}\s+(.+)$', multiLine: true)
          .allMatches(text)
          .map((m) => m.group(1)!.trim())
          .take(6)
          .join(' / ');
      leaves.add(BrainNode(
        uri: 'novel://$pid/resources/${d.id}',
        title: d.title,
        l0: _clip('${d.title}：${heads.isEmpty ? text : heads}', 110),
        l1: _clip('${d.title}\n${heads}\n${text}', 900),
        source: 'kb:${d.id}',
      ));
    }
    final plot = File(joinPath([store.root, pid, 'plot', 'program.json']));
    if (plot.existsSync()) {
      final j = textio.readJson(plot);
      if (j is Map) {
        final units = (j['units'] as List?)?.length ?? 0;
        leaves.add(BrainNode(
          uri: 'novel://$pid/resources/plot',
          title: '剧情程式',
          l0: _clip('剧情程式：${j['digest'] ?? ''}（$units 个单元）', 110),
          l1: _clip('${j['digest'] ?? ''}\n单元 $units 个，章节 ${(j['chapters'] as List?)?.length ?? 0} 章', 900),
          source: 'file:${plot.path}',
        ));
      }
    }
    final dec = DecisionLog(store.root).all(pid);
    if (dec.isNotEmpty) {
      final lines = dec.map((d) => d.line).toList();
      leaves.add(BrainNode(
        uri: 'novel://$pid/memory/decisions',
        title: '做过的结论',
        l0: _clip('决策 ${dec.length} 条：${lines.last}', 110),
        l1: _clip(lines.sublist(dec.length > 12 ? dec.length - 12 : 0).join('\n'), 900),
        source: 'log:decisions',
      ));
    }
    final prefs = PrefsLedger(store.root).active(pid);
    if (prefs.isNotEmpty) {
      final lines = prefs.map((p) => '${p.kindLabel}：${p.text}').toList();
      leaves.add(BrainNode(
        uri: 'novel://$pid/memory/prefs',
        title: '用户立的规矩',
        l0: _clip('规矩 ${prefs.length} 条：${lines.first}', 110),
        l1: _clip(lines.join('\n'), 900),
        source: 'log:prefs',
      ));
    }
    final book = store.get(pid);
    if (book != null) {
      if (book.facts.isNotEmpty) {
        final lines = book.facts.map((f) => '${f.key}：${f.value}').toList();
        leaves.add(BrainNode(
          uri: 'novel://$pid/memory/facts',
          title: '已确立事实',
          l0: _clip('事实 ${lines.length} 条：${lines.first}', 110),
          l1: _clip(lines.take(40).join('\n'), 900),
          source: 'log:facts',
        ));
      }
      if (book.states.isNotEmpty) {
        final lines = book.states
            .map((s) => '${s.character}${s.location.isEmpty ? '' : '@${s.location}'}：${s.condition}')
            .toList();
        leaves.add(BrainNode(
          uri: 'novel://$pid/memory/states',
          title: '角色当前状态',
          l0: _clip('状态 ${lines.length} 条：${lines.last}', 110),
          l1: _clip(lines.take(40).join('\n'), 900),
          source: 'log:states',
        ));
      }
    }
    final entries = _jsonl(entriesOf(pid));
    if (entries.isNotEmpty) {
      final byKind = <String, List<String>>{};
      for (final e in entries) {
        final k = '${e['kind'] ?? 'experience'}';
        byKind.putIfAbsent(k, () => []).add('${e['title'] ?? ''}：${e['content'] ?? ''}');
      }
      for (final k in byKind.keys) {
        final lines = byKind[k]!;
        leaves.add(BrainNode(
          uri: 'novel://$pid/agent/$k',
          title: '经验·$k',
          l0: _clip('$k ${lines.length} 条：${lines.last}', 110),
          l1: _clip(lines.sublist(lines.length > 12 ? lines.length - 12 : 0).join('\n'), 900),
          source: 'entries:$k',
        ));
      }
    }
    final sessionsDir = Directory(joinPath([dirOf(pid), 'sessions']));
    if (sessionsDir.existsSync()) {
      final files = sessionsDir.listSync().whereType<File>().toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      if (files.isNotEmpty) {
        final latest = textio.readText(files.first);
        leaves.add(BrainNode(
          uri: 'novel://$pid/sessions/archive',
          title: '会话归档',
          l0: _clip('已归档 ${files.length} 轮：${_clip(latest, 80)}', 110),
          l1: _clip(files.take(10).map((f) =>
              '${f.path.split(RegExp(r'[\\/]')).last} ${_clip(textio.readText(f), 120)}').join('\n'), 900),
          source: 'sessions',
        ));
      }
    }

    // 目录层：OpenViking 的「先看目录摘要再决定要不要深入」。
    final groups = <String, List<BrainNode>>{};
    for (final n in leaves) {
      groups.putIfAbsent(n.section, () => []).add(n);
    }
    return [
      for (final g in groups.entries)
        BrainNode(
          uri: 'novel://$pid/${g.key}',
          title: g.key,
          l0: _clip('${g.key}：${g.value.length} 项 · ${g.value.map((n) => n.title).join(' / ')}', 110),
          l1: g.value.map((n) => '${n.title} — ${n.l0}').join('\n'),
          source: 'section:${g.key}',
          children: g.value.length,
        ),
      ...leaves,
    ];
  }
}
