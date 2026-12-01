/// 记忆回落：一章写完，从正文里抽出**摘要 / 事实 / 角色状态**三样。
///
/// 为什么必须有它：`facts.jsonl` 和 `states.jsonl` 的存储层早就搬过来了，
/// 但**写它们的那一路从来没搬** —— 于是上下文里「已确立事实」「角色当前状态」
/// 两块永远是空的，写到第 20 章时模型对前 19 章发生过什么一无所知。
/// 这不是"少个功能"，是"一致性从根上就没数据"。
///
/// 与 Python 版 `project/absorb.py` 的分工一致：一次 digest 出三样，省往返。
/// 但**不照搬它的 `_apply` 覆盖语义** —— 这里只追加，不改写已有记录。
library;

import 'dart:convert';

import 'llm.dart';
import 'models.dart';
import 'prompt_store.dart';
import 'store_api.dart';

class AbsorbOutcome {
  AbsorbOutcome({
    required this.summary,
    required this.facts,
    required this.states,
    required this.newCharacters,
  });

  final String summary;
  final int facts;
  final int states;

  /// 本章新出现、被自动建卡的人数。漏登一个人，后面他再出现就会被当成新人。
  final int newCharacters;

  Map<String, Object?> toJson() => {
        'summary': summary,
        'facts': facts,
        'states': states,
        'newCharacters': newCharacters,
      };
}

class Absorber {
  Absorber({required this.store, required this.llm});

  final StoreApi store;
  final LlmClient llm;

  /// 太短不抽：半截正文抽出来的"事实"污染比没有更糟。
  static const int minChars = 200;

  /// 单章最多看这么多字。超长章节取开头 + 结尾，中间留一次读取的余地。
  static const int maxChars = 16000;

  Future<AbsorbOutcome?> absorb(String pid, String cid,
      {String modelRef = ''}) async {
    final book = store.get(pid);
    if (book == null) return null;
    final ch = book.chapter(cid);
    if (ch == null) return null;

    final raw = store.readChapter(pid, cid).trim();
    if (raw.length < minChars) return null;

    final text = raw.length <= maxChars
        ? raw
        : '${raw.substring(0, 4000)}\n……\n'
            '${raw.substring(raw.length - (maxChars - 4000))}';

    final prompt = PromptStore.instance.fill('usr.absorb.chapter', {
      'title': ch.display,
      'text': text,
    });

    final (reply, _, mdl) = await llm.call(
      modelRef: modelRef,
      messages: [
        {'role': 'user', 'content': prompt}
      ],
      caps: const ['chat', 'json'],
      purpose: 'absorb',
      bookId: pid,
    );

    final doc = _jsonObject(reply.content);
    if (doc == null) {
      throw StateError('回落解析失败（${mdl.id} 回了 ${reply.content.length} 字，'
          '没有可用的 JSON 对象）');
    }

    // ---- 摘要
    final summary = '${doc['summary'] ?? ''}'.trim();
    if (summary.isNotEmpty) {
      store.setSummary(pid, cid,
          summary.length > 120 ? summary.substring(0, 120) : summary);
    }

    // ---- 事实：只追加。冲突检测是 review 的事，这里不做判断。
    final facts = <Fact>[];
    for (final f in (doc['facts'] as List?) ?? const []) {
      if (f is! Map) continue;
      final k = '${f['key'] ?? ''}'.trim();
      final v = '${f['value'] ?? ''}'.trim();
      if (k.isEmpty || v.isEmpty) continue;
      facts.add(Fact(
        key: k.length > 60 ? k.substring(0, 60) : k,
        value: v.length > 120 ? v.substring(0, 120) : v,
        chapter: cid,
        quote: '${f['quote'] ?? ''}'.trim(),
      ));
    }
    if (facts.isNotEmpty) store.appendFacts(pid, facts);

    // ---- 角色状态 + 自动建卡
    final states = <CharState>[];
    var created = 0;
    final fresh = store.get(pid) ?? book;
    final known = {for (final c in fresh.characters) c.name};
    final additions = <Character>[];

    for (final s in (doc['states'] as List?) ?? const []) {
      if (s is! Map) continue;
      final name = '${s['character'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final rel = s['relations'];
      states.add(CharState(
        character: name,
        chapter: cid,
        desc: '${s['desc'] ?? ''}'.trim(),
        location: '${s['location'] ?? ''}'.trim(),
        condition: '${s['condition'] ?? ''}'.trim(),
        knows: [
          for (final k in (s['knows'] as List?) ?? const [])
            if ('$k'.trim().isNotEmpty) '$k'.trim()
        ],
        relations: rel is Map
            ? {for (final e in rel.entries) '${e.key}': '${e.value}'}
            : const {},
      ));

      if (!known.contains(name)) {
        known.add(name);
        additions.add(Character(
          id: 'c${fresh.characters.length + additions.length + 1}',
          name: name,
          desc: '${s['desc'] ?? ''}'.trim(),
          firstChapter: cid,
        ));
        created++;
      }
    }
    if (states.isNotEmpty) store.appendStates(pid, states);

    if (additions.isNotEmpty) {
      // 重新读一次再写：这期间可能有人改了角色卡，别拿旧对象覆盖
      final b2 = store.get(pid);
      if (b2 != null) {
        b2.characters.addAll(additions);
        store.save(b2);
      } else {
        created = 0;
      }
    }

    return AbsorbOutcome(
      summary: summary,
      facts: facts.length,
      states: states.length,
      newCharacters: created,
    );
  }

  /// 从模型输出里抠 JSON 对象。模型常裹 ```json 或前后带几句客套话。
  Map<String, Object?>? _jsonObject(String raw) {
    var s = raw.trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(s);
    if (fence != null) s = fence.group(1)!.trim();
    final a = s.indexOf('{');
    final b = s.lastIndexOf('}');
    if (a < 0 || b <= a) return null;
    try {
      final v = jsonDecode(s.substring(a, b + 1));
      if (v is Map) return v.map((k, x) => MapEntry('$k', x));
    } catch (_) {
      // 落到返回 null，由调用方报「回落解析失败」
    }
    return null;
  }
}
