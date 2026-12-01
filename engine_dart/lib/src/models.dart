/// 小说项目的领域模型 —— 与 Python `project/store.py` 的 pydantic 模型字段**逐一对齐**。
///
/// 三条不能动的规矩：
/// 1. **字段顺序就是落盘顺序**。pydantic 按声明顺序序列化，这里的 toJson 也必须同序，
///    否则同一本书两个实现写出来的 `project.json` 会有无意义的 diff。
/// 2. **字段集必须一致**。pydantic 会把默认值也写出来（`"summary": ""`），
///    少写一个字段，Python 版读回来会补默认值 —— 看着没事，但字节已经不同了。
/// 3. **读要宽容**：pydantic 的 lax 模式会把 `"3"` 转成 3、把 null 当默认值。
///    老数据里这些都真实存在过，Dart 侧照做，别在这里比 Python 更严格。
library;

int _asInt(Object? v, [int def = 0]) {
  if (v == null) return def;
  if (v is int) return v;
  if (v is double) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? def;
  return def;
}

double _asDouble(Object? v, [double def = 0]) {
  if (v == null) return def;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim()) ?? def;
  return def;
}

String _asStr(Object? v, [String def = '']) {
  if (v == null) return def;
  if (v is String) return v;
  return '$v';
}

List<String> _asStrList(Object? v) {
  if (v is List) return v.map((e) => _asStr(e)).toList();
  return const <String>[];
}

Map<String, Object?> _obj(Object? v) =>
    v is Map ? v.map((k, value) => MapEntry('$k', value)) : const <String, Object?>{};

/// 场景是长篇最小的结构单位。一章可以有多个场景（换地点/换视角）。
class Scene {
  Scene({
    required this.id,
    this.location = '',
    this.time = '',
    List<String>? present,
    this.intent = '',
    this.turn = '',
    this.words = 0,
  }) : present = present ?? <String>[];

  final String id;
  String location;
  String time;

  /// 在场角色 id，决定加载谁的角色卡。
  List<String> present;
  String intent;

  /// 这一场结束时局面如何改变。
  String turn;
  int words;

  factory Scene.fromJson(Map<String, Object?> j) => Scene(
        id: _asStr(j['id']),
        location: _asStr(j['location']),
        time: _asStr(j['time']),
        present: _asStrList(j['present']),
        intent: _asStr(j['intent']),
        turn: _asStr(j['turn']),
        words: _asInt(j['words']),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'location': location,
        'time': time,
        'present': present,
        'intent': intent,
        'turn': turn,
        'words': words,
      };
}

class Chapter {
  Chapter({
    required this.id,
    this.title = '',
    this.order = 0,
    this.volume = 1,
    this.summary = '',
    this.pov = '',
    // 蓝图三件：什么时间、在哪、这一章要干什么活。
    // 写作器写正文时按这三个约束，不靠它自由发挥 —— 这是「章节蓝图」能被执行的开关。
    this.time = '',
    this.place = '',
    this.purpose = '',
    this.words = 0,
    this.updated = 0,
    List<Scene>? scenes,
    List<String>? debts,
    List<String>? hooks,
    List<String>? beats,
    List<String>? cast,
    this.contentHash = '',
    this.absorbedHash = '',
  })  : scenes = scenes ?? <Scene>[],
        debts = debts ?? <String>[],
        hooks = hooks ?? <String>[],
        beats = beats ?? <String>[],
        cast = cast ?? <String>[];

  final String id;
  String title;
  int order;
  int volume;
  String summary;

  /// 主视角角色 id。
  String pov;

  /// 故事的时点（如「开篇第 3 天 · 傍晚」）、地点（如「陆府西跨院」）、
  /// 这一章要完成的叙事任务（如「让女主第一次看见玉佩」）。
  String time;
  String place;
  String purpose;
  int words;
  double updated;
  List<Scene> scenes;

  /// 本章要回收的伏笔 / 本章埋下的伏笔 / 本章发生了什么 / 登场角色 id。
  List<String> debts;
  List<String> hooks;
  List<String> beats;
  List<String> cast;

  /// 正文内容指纹：事实和状态记下抽取时的指纹，正文一改就能比出「这批记忆过期了」。
  String contentHash;

  /// 最近一次成功回落时的正文指纹。用来判断「这次保存要不要重跑回落」。
  String absorbedHash;

  String get display => title.isEmpty ? id : title;

  factory Chapter.fromJson(Map<String, Object?> j) => Chapter(
        id: _asStr(j['id']),
        title: _asStr(j['title']),
        order: _asInt(j['order']),
        volume: _asInt(j['volume'], 1),
        summary: _asStr(j['summary']),
        pov: _asStr(j['pov']),
        time: _asStr(j['time']),
        place: _asStr(j['place']),
        purpose: _asStr(j['purpose']),
        words: _asInt(j['words']),
        updated: _asDouble(j['updated']),
        scenes: [
          for (final e in (j['scenes'] as List?) ?? const [])
            Scene.fromJson(_obj(e)),
        ],
        debts: _asStrList(j['debts']),
        hooks: _asStrList(j['hooks']),
        beats: _asStrList(j['beats']),
        cast: _asStrList(j['cast']),
        contentHash: _asStr(j['content_hash']),
        absorbedHash: _asStr(j['absorbed_hash']),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'order': order,
        'volume': volume,
        'summary': summary,
        'pov': pov,
        'time': time,
        'place': place,
        'purpose': purpose,
        'words': words,
        'updated': updated,
        'scenes': [for (final s in scenes) s.toJson()],
        'debts': debts,
        'hooks': hooks,
        'beats': beats,
        'cast': cast,
        'content_hash': contentHash,
        'absorbed_hash': absorbedHash,
      };
}

class Volume {
  Volume({this.index = 1, this.title = '', this.summary = ''});

  int index;
  String title;

  /// 卷级摘要，长篇的分层关键。
  String summary;

  String get display => title.isEmpty ? '第$index卷' : title;

  factory Volume.fromJson(Map<String, Object?> j) => Volume(
        index: _asInt(j['index'], 1),
        title: _asStr(j['title']),
        summary: _asStr(j['summary']),
      );

  Map<String, Object?> toJson() => {'index': index, 'title': title, 'summary': summary};
}

/// 伏笔账本的一条。埋设与回收成对记账，超期未收就该报警。
class Debt {
  Debt({
    required this.id,
    required this.name,
    this.planted = '',
    this.due = '',
    this.resolved = '',
    this.note = '',
  });

  final String id;
  String name;

  /// 埋设章节 id / 计划回收章节 id / 实际回收章节 id。
  String planted;
  String due;
  String resolved;
  String note;

  bool get open => resolved.isEmpty;

  factory Debt.fromJson(Map<String, Object?> j) => Debt(
        id: _asStr(j['id']),
        name: _asStr(j['name']),
        planted: _asStr(j['planted']),
        due: _asStr(j['due']),
        resolved: _asStr(j['resolved']),
        note: _asStr(j['note']),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'planted': planted,
        'due': due,
        'resolved': resolved,
        'note': note,
      };
}

/// 一条已确立的客观事实。漂移的根源是这些细节只存在于正文里。
class Fact {
  Fact({
    required this.key,
    required this.value,
    this.chapter = '',
    this.quote = '',
    this.entity = '',
    this.sourceHash = '',
  });

  /// 归一化键，如 `陈屿.疤.来源`。
  String key;
  String value;
  String chapter;
  String quote;
  String entity;

  /// 抽取时正文的指纹，与 chapter.contentHash 比对判断时效。
  String sourceHash;

  factory Fact.fromJson(Map<String, Object?> j) => Fact(
        key: _asStr(j['key']),
        value: _asStr(j['value']),
        chapter: _asStr(j['chapter']),
        quote: _asStr(j['quote']),
        entity: _asStr(j['entity']),
        sourceHash: _asStr(j['source_hash']),
      );

  Map<String, Object?> toJson() => {
        'key': key,
        'value': value,
        'chapter': chapter,
        'quote': quote,
        'entity': entity,
        'source_hash': sourceHash,
      };
}

/// 某个角色在某一章结束时的状态。按章存成轨迹，不覆盖。
class CharState {
  CharState({
    required this.character,
    this.chapter = '',
    this.desc = '',
    this.location = '',
    this.condition = '',
    List<String>? knows,
    Map<String, String>? relations,
    this.sourceHash = '',
  })  : knows = knows ?? <String>[],
        relations = relations ?? <String, String>{};

  String character;
  String chapter;

  /// 首次出现时的一句话，用于自动建卡。
  String desc;
  String location;
  String condition;
  List<String> knows;
  Map<String, String> relations;
  String sourceHash;

  factory CharState.fromJson(Map<String, Object?> j) => CharState(
        character: _asStr(j['character']),
        chapter: _asStr(j['chapter']),
        desc: _asStr(j['desc']),
        location: _asStr(j['location']),
        condition: _asStr(j['condition']),
        knows: _asStrList(j['knows']),
        relations: {
          for (final e in _obj(j['relations']).entries) e.key: _asStr(e.value),
        },
        sourceHash: _asStr(j['source_hash']),
      );

  Map<String, Object?> toJson() => {
        'character': character,
        'chapter': chapter,
        'desc': desc,
        'location': location,
        'condition': condition,
        'knows': knows,
        'relations': relations,
        'source_hash': sourceHash,
      };
}

/// 角色档案。写第 40 章需要知道这个人的说话方式、身份、外貌，而不是一句「沉默记仇」。
class Character {
  Character({
    required this.id,
    required this.name,
    List<String>? aliases,
    this.role = '',
    this.gender = '',
    this.age = '',
    this.identity = '',
    this.appearance = '',
    this.personality = '',
    this.skills = '',
    this.background = '',
    this.speech = '',
    // 人物内核四件：没有它们，人物只是功能位，剧情只能靠外部事件推 —— 那是模板的根源。
    this.want = '',
    this.need = '',
    this.flaw = '',
    this.wound = '',
    this.relations = '',
    this.voice = '',
    this.firstChapter = '',
    this.status = '',
    this.location = '',
    this.desc = '',
    this.updated = 0,
  }) : aliases = aliases ?? <String>[];

  final String id;
  String name;

  /// 别名/称谓：林医生、知夏。
  List<String> aliases;

  /// 主角 / 配角 / 反派 / 龙套。
  String role;
  String gender;
  String age;
  String identity;
  String appearance;
  String personality;
  String skills;
  String background;
  String speech;

  /// 表层欲望：他以为自己要什么（推动情节）。
  String want;

  /// 深层需要：他真正缺什么，通常和 [want] 冲突（推动转变）。
  String need;

  /// 缺陷：会让他做出错事的那一点。剧情里每一次「他本可以不这样」都从这里长出来。
  String flaw;

  /// 创伤：过去发生了什么，塑造了 [flaw]。
  String wound;

  String relations;

  /// 声线锚点，转剧本时复用。
  String voice;
  String firstChapter;
  String status;
  String location;

  /// 一句话摘要（兼容旧数据 / 上下文速览）。
  String desc;
  double updated;

  factory Character.fromJson(Map<String, Object?> j) => Character(
        id: _asStr(j['id']),
        name: _asStr(j['name']),
        aliases: _asStrList(j['aliases']),
        role: _asStr(j['role']),
        gender: _asStr(j['gender']),
        age: _asStr(j['age']),
        identity: _asStr(j['identity']),
        appearance: _asStr(j['appearance']),
        personality: _asStr(j['personality']),
        skills: _asStr(j['skills']),
        background: _asStr(j['background']),
        speech: _asStr(j['speech']),
        want: _asStr(j['want']),
        need: _asStr(j['need']),
        flaw: _asStr(j['flaw']),
        wound: _asStr(j['wound']),
        relations: _asStr(j['relations']),
        voice: _asStr(j['voice']),
        firstChapter: _asStr(j['first_chapter']),
        status: _asStr(j['status']),
        location: _asStr(j['location']),
        desc: _asStr(j['desc']),
        updated: _asDouble(j['updated']),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'aliases': aliases,
        'role': role,
        'gender': gender,
        'age': age,
        'identity': identity,
        'appearance': appearance,
        'personality': personality,
        'skills': skills,
        'background': background,
        'speech': speech,
        'want': want,
        'need': need,
        'flaw': flaw,
        'wound': wound,
        'relations': relations,
        'voice': voice,
        'first_chapter': firstChapter,
        'status': status,
        'location': location,
        'desc': desc,
        'updated': updated,
      };
}

class Project {
  Project({
    required this.id,
    this.title = '',
    this.premise = '',
    this.logline = '',
    this.genre = '',
    this.targetWords = 0,
    this.created = 0,
    this.updated = 0,
    List<Chapter>? chapters,
    List<Character>? characters,
    List<Volume>? volumes,
    List<Debt>? debts,
    List<Fact>? facts,
    List<CharState>? states,
    this.styleProfile = '',
    List<String>? factsTried,
  })  : chapters = chapters ?? <Chapter>[],
        characters = characters ?? <Character>[],
        volumes = volumes ?? <Volume>[],
        debts = debts ?? <Debt>[],
        facts = facts ?? <Fact>[],
        states = states ?? <CharState>[],
        factsTried = factsTried ?? <String>[];

  final String id;
  String title;

  /// 一句话故事前提。
  String premise;

  /// 全书摘要（滚动更新，长篇必需）。
  String logline;
  String genre;
  int targetWords;
  double created;
  double updated;
  List<Chapter> chapters;
  List<Character> characters;
  List<Volume> volumes;
  List<Debt> debts;
  List<Fact> facts;
  List<CharState> states;

  /// 绑定的文风档案名，空则按书名找。
  String styleProfile;

  /// 已经抽过事实的章（抽到 0 条也算）。
  List<String> factsTried;

  Chapter? chapter(String cid) {
    for (final c in chapters) {
      if (c.id == cid) return c;
    }
    return null;
  }

  List<Chapter> ordered() {
    final seq = [...chapters];
    seq.sort((a, b) {
      final byOrder = a.order.compareTo(b.order);
      return byOrder != 0 ? byOrder : a.id.compareTo(b.id);
    });
    return seq;
  }

  Chapter? previous(String cid) {
    final seq = ordered();
    for (var i = 0; i < seq.length; i++) {
      if (seq[i].id == cid) return i > 0 ? seq[i - 1] : null;
    }
    return null;
  }

  Volume? volumeOf(int index) {
    for (final v in volumes) {
      if (v.index == index) return v;
    }
    return null;
  }

  List<Debt> openDebts() => debts.where((d) => d.open).toList();

  Character? character(String cid) {
    for (final c in characters) {
      if (c.id == cid) return c;
    }
    return null;
  }

  factory Project.fromJson(Map<String, Object?> j) => Project(
        id: _asStr(j['id']),
        title: _asStr(j['title']),
        premise: _asStr(j['premise']),
        logline: _asStr(j['logline']),
        genre: _asStr(j['genre']),
        targetWords: _asInt(j['target_words']),
        created: _asDouble(j['created']),
        updated: _asDouble(j['updated']),
        chapters: [
          for (final e in (j['chapters'] as List?) ?? const [])
            Chapter.fromJson(_obj(e)),
        ],
        characters: [
          for (final e in (j['characters'] as List?) ?? const [])
            Character.fromJson(_obj(e)),
        ],
        volumes: [
          for (final e in (j['volumes'] as List?) ?? const []) Volume.fromJson(_obj(e)),
        ],
        debts: [
          for (final e in (j['debts'] as List?) ?? const []) Debt.fromJson(_obj(e)),
        ],
        facts: [
          for (final e in (j['facts'] as List?) ?? const []) Fact.fromJson(_obj(e)),
        ],
        states: [
          for (final e in (j['states'] as List?) ?? const [])
            CharState.fromJson(_obj(e)),
        ],
        styleProfile: _asStr(j['style_profile']),
        factsTried: _asStrList(j['facts_tried']),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'premise': premise,
        'logline': logline,
        'genre': genre,
        'target_words': targetWords,
        'created': created,
        'updated': updated,
        'chapters': [for (final c in chapters) c.toJson()],
        'characters': [for (final c in characters) c.toJson()],
        'volumes': [for (final v in volumes) v.toJson()],
        'debts': [for (final d in debts) d.toJson()],
        'facts': [for (final f in facts) f.toJson()],
        'states': [for (final s in states) s.toJson()],
        'style_profile': styleProfile,
        'facts_tried': factsTried,
      };
}
