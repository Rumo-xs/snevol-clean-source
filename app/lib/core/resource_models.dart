/// 知识库与技能包的视图模型。字段与 engine 侧返回一一对应。
library;

class KnowledgeDocInfo {
  KnowledgeDocInfo({
    required this.id,
    required this.title,
    required this.kind,
    required this.scope,
    required this.scopeRef,
    required this.scopeLabel,
    this.group = '',
    required this.preview,
    required this.tags,
    required this.enabled,
    required this.always,
    required this.chars,
    required this.chunks,
    required this.source,
    required this.origin,
    required this.updated,
    this.shared = false,
  });

  final String id;
  final String title;
  final String kind;
  final String scope;
  final String scopeRef;
  final String scopeLabel;

  /// 分组名。空串 = 未分组（界面上单列一节，排在最后）。
  final String group;
  final String preview;
  final List<String> tags;
  final bool enabled;
  final bool always;

  /// 是否共享到全局库。只改标记，内容仍在本项目 —— 全局那边是引用读取。
  final bool shared;

  final int chars;
  final int chunks;
  final String source;
  final String origin;
  final double updated;

  factory KnowledgeDocInfo.fromJson(Map<String, dynamic> j) => KnowledgeDocInfo(
        id: j['id'] as String,
        title: (j['title'] as String?)?.isNotEmpty == true ? j['title'] as String : j['id'] as String,
        kind: j['kind'] as String? ?? 'doc',
        scope: j['scope'] as String? ?? 'global',
        scopeRef: j['scope_ref'] as String? ?? '',
        scopeLabel: j['scope_label'] as String? ?? '全书',
        group: j['group'] as String? ?? '',
        preview: j['preview'] as String? ?? '',
        tags: ((j['tags'] as List?) ?? []).map((e) => '$e').toList(),
        enabled: j['enabled'] as bool? ?? true,
        always: j['always'] as bool? ?? false,
        shared: j['shared'] as bool? ?? false,
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        chunks: (j['chunks'] as num?)?.toInt() ?? 0,
        source: j['source'] as String? ?? 'paste',
        origin: j['origin'] as String? ?? '',
        updated: (j['updated'] as num?)?.toDouble() ?? 0,
      );
}

class SkillInfo {
  SkillInfo({
    required this.slug,
    required this.name,
    required this.description,
    required this.whenToUse,
    required this.version,
    required this.enabled,
    required this.autoLoad,
    required this.files,
    required this.chars,
    required this.source,
    required this.warnings,
  });

  final String slug;
  final String name;
  final String description;
  final String whenToUse;
  final String version;
  final bool enabled;
  final bool autoLoad;
  final int files;
  final int chars;
  final String source;
  final List<String> warnings;

  factory SkillInfo.fromJson(Map<String, dynamic> j) => SkillInfo(
        slug: j['slug'] as String,
        name: (j['name'] as String?)?.isNotEmpty == true ? j['name'] as String : j['slug'] as String,
        description: j['description'] as String? ?? '',
        whenToUse: j['when_to_use'] as String? ?? '',
        version: j['version'] as String? ?? '',
        enabled: j['enabled'] as bool? ?? true,
        autoLoad: j['auto_load'] as bool? ?? false,
        files: (j['files'] as num?)?.toInt() ?? 0,
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        source: j['source'] as String? ?? '',
        warnings: ((j['warnings'] as List?) ?? []).map((e) => '$e').toList(),
      );
}

class KnowledgeHit {
  KnowledgeHit({
    required this.docId,
    required this.title,
    required this.heading,
    required this.score,
    required this.chars,
    required this.snippet,
    required this.always,
  });

  final String docId;
  final String title;
  final String heading;
  final double score;
  final int chars;
  final String snippet;
  final bool always;

  factory KnowledgeHit.fromJson(Map<String, dynamic> j) => KnowledgeHit(
        docId: j['doc_id'] as String? ?? '',
        title: j['title'] as String? ?? '',
        heading: j['heading'] as String? ?? '',
        score: (j['score'] as num?)?.toDouble() ?? 0,
        chars: (j['chars'] as num?)?.toInt() ?? 0,
        snippet: j['snippet'] as String? ?? '',
        always: j['always'] as bool? ?? false,
      );

  String get label => heading.isEmpty ? '《$title》' : '《$title》·$heading';
}
