/// 音色目录与「谁用什么声音」的配音表。
///
/// 音色是厂商资源，不在代码里硬编码太多：内置只放两家最常见的公开音色，
/// 其余靠用户填 voice id。理由很实际 —— TTS 音色列表变化比模型快得多，
/// 写死在代码里，下个月就有一半是错的。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';

class TtsVoice {
  const TtsVoice({
    required this.provider,
    required this.model,
    required this.voice,
    required this.label,
    this.gender = 'neutral',
    this.tags = const [],
    this.builtin = true,
  });

  final String provider;
  final String model;

  /// 请求体里的 `voice` 字段原样值。
  final String voice;
  final String label;
  final String gender; // male / female / neutral
  final List<String> tags;
  final bool builtin;

  String get key => '$provider|$model|$voice';

  Map<String, Object?> toJson() => {
        'provider': provider,
        'model': model,
        'voice': voice,
        'label': label,
        'gender': gender,
        'tags': tags,
        'builtin': builtin,
      };
}

class VoiceAssignment {
  VoiceAssignment({
    required this.voice,
    this.speed = 1.0,
    this.note = '',
    this.provider = '',
    this.model = '',
  });

  String voice;
  double speed;
  String note;

  /// 单个角色可以覆盖厂商 / 模型（比如主角用另一家的音色）。
  String provider;
  String model;

  Map<String, Object?> toJson() => {
        'voice': voice,
        'speed': speed,
        'note': note,
        if (provider.isNotEmpty) 'provider': provider,
        if (model.isNotEmpty) 'model': model,
      };

  static VoiceAssignment fromJson(Map<String, Object?> j) => VoiceAssignment(
        voice: '${j['voice'] ?? ''}',
        speed: _num(j['speed'], 1.0),
        note: '${j['note'] ?? ''}',
        provider: '${j['provider'] ?? ''}',
        model: '${j['model'] ?? ''}',
      );
}

/// 一本书的配音表。存 `<书>/audio/cast.json` —— 跟着书走，
/// 换机器、拷贝整本书，声音设定不会丢。
class TtsCast {
  TtsCast({
    this.provider = '',
    this.model = '',
    required this.narrator,
    required this.unknown,
    Map<String, VoiceAssignment>? characters,
  }) : characters = characters ?? {};

  String provider;
  String model;
  VoiceAssignment narrator;
  VoiceAssignment unknown;
  final Map<String, VoiceAssignment> characters;

  bool get configured => narrator.voice.isNotEmpty;

  VoiceAssignment? forSpeaker(String speaker) {
    if (speaker == '旁白') return narrator;
    if (speaker == '未知') return unknown;
    return characters[speaker];
  }

  /// 自动分配：先按性别分流，再在同类音色里错开，避免两个角色同声。
  ///
  /// 不追求「像」—— 只求**一听能分清是谁**。真正的音色微调留给用户。
  void autoAssign(Iterable<(String, String)> people, List<TtsVoice> voices,
      {Set<String> avoid = const {}}) {
    final used = <String>{...avoid};

    TtsVoice? take(List<TtsVoice> pool, int Function() next) {
      if (pool.isEmpty) return null;
      // 先用没被占的，全占了再从池子里轮 —— 宁可撞音，也不能没声音。
      // 起点只取一次：在循环里调 next() 会每轮都往前走一格，
      // 池子里明明还有空音色也会被跳过（实测旁白和主角撞成同一个声音）。
      final base = next();
      for (var i = 0; i < pool.length; i++) {
        final v = pool[(base + i) % pool.length];
        if (!used.contains(v.voice)) {
          used.add(v.voice);
          return v;
        }
      }
      final v = pool[base % pool.length];
      used.add(v.voice);
      return v;
    }

    var mi = 0, fi = 0, ni = 0;
    for (final (name, gender) in people) {
      if (name.trim().isEmpty) continue;
      final g = _genderOf(gender);
      TtsVoice? pick;
      if (g == 'male') {
        pick = take(voices.where((v) => v.gender == 'male').toList(), () => mi++);
      } else if (g == 'female') {
        pick = take(voices.where((v) => v.gender == 'female').toList(), () => fi++);
      } else {
        pick = take(voices, () => ni++);
      }
      final v = pick ?? (voices.isEmpty ? null : voices[0]);
      if (v == null) continue;
      characters[name] = VoiceAssignment(voice: v.voice, speed: 1.0);
    }
  }

  Map<String, Object?> toJson() => {
        'version': 1,
        'provider': provider,
        'model': model,
        'narrator': narrator.toJson(),
        'unknown': unknown.toJson(),
        'characters': {
          for (final e in characters.entries) e.key: e.value.toJson(),
        },
      };

  static TtsCast fromJson(Map<String, Object?> j) {
    final chars = <String, VoiceAssignment>{};
    final raw = (j['characters'] as Map?) ?? const {};
    for (final e in raw.entries) {
      if (e.value is Map) {
        chars['${e.key}'] =
            VoiceAssignment.fromJson((e.value as Map).cast<String, Object?>());
      }
    }
    VoiceAssignment assign(Object? v, String fallback) {
      if (v is Map) return VoiceAssignment.fromJson(v.cast<String, Object?>());
      return VoiceAssignment(voice: fallback);
    }

    return TtsCast(
      provider: '${j['provider'] ?? ''}',
      model: '${j['model'] ?? ''}',
      narrator: assign(j['narrator'], ''),
      unknown: assign(j['unknown'], ''),
      characters: chars,
    );
  }
}

/// 内置音色。`label` 写使用感受而不是音色名 —— 用户在列表里挑的是"听起来像谁"。
const List<TtsVoice> builtinVoices = [
  // SiliconFlow / CosyVoice2（OpenAI 兼容 /audio/speech，按字符计费，中文自然）
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'alex',
      label: '沉稳男声',
      gender: 'male',
      tags: ['叙述', '中年']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'benjamin',
      label: '低沉男声',
      gender: 'male',
      tags: ['反派', '压迫感']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'charles',
      label: '清朗男声',
      gender: 'male',
      tags: ['少年', '干净']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'david',
      label: '温润男声',
      gender: 'male',
      tags: ['书生', '柔和']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'anna',
      label: '柔和女声',
      gender: 'female',
      tags: ['叙述', '温柔']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'bella',
      label: '明亮女声',
      gender: 'female',
      tags: ['少女', '活泼']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'claire',
      label: '清冷女声',
      gender: 'female',
      tags: ['高冷', '克制']),
  TtsVoice(
      provider: 'siliconflow',
      model: 'FunAudioLLM/CosyVoice2-0.5B',
      voice: 'diana',
      label: '成熟女声',
      gender: 'female',
      tags: ['御姐', '稳重']),
  // OpenAI
  TtsVoice(
      provider: 'openai',
      model: 'tts-1',
      voice: 'alloy',
      label: '中性·均衡',
      gender: 'neutral',
      tags: ['通用']),
  TtsVoice(
      provider: 'openai',
      model: 'tts-1',
      voice: 'echo',
      label: '中性·沉稳',
      gender: 'male',
      tags: ['叙述']),
  TtsVoice(
      provider: 'openai',
      model: 'tts-1',
      voice: 'nova',
      label: '中性·明亮',
      gender: 'female',
      tags: ['年轻']),
  TtsVoice(
      provider: 'openai',
      model: 'tts-1',
      voice: 'onyx',
      label: '中性·厚重',
      gender: 'male',
      tags: ['旁白']),
  TtsVoice(
      provider: 'openai',
      model: 'tts-1',
      voice: 'shimmer',
      label: '中性·轻盈',
      gender: 'female',
      tags: ['温柔']),
];

/// 用户自定义音色：`<home>/tts/voices.json`，数组，字段同 [TtsVoice.toJson]。
class VoiceStore {
  static String get file => joinPath([Paths.home, 'tts', 'voices.json']);

  static List<TtsVoice> load() {
    final f = File(file);
    if (!f.existsSync()) return const [];
    try {
      final data = jsonDecode(f.readAsStringSync());
      if (data is! List) return const [];
      return [
        for (final e in data)
          if (e is Map)
            TtsVoice(
              provider: '${e['provider'] ?? ''}',
              model: '${e['model'] ?? ''}',
              voice: '${e['voice'] ?? ''}',
              label: '${e['label'] ?? e['voice'] ?? ''}',
              gender: '${e['gender'] ?? 'neutral'}',
              tags: [
                for (final t in ((e['tags'] as List?) ?? const [])) '$t'
              ],
              builtin: false,
            ),
      ].where((v) => v.voice.isNotEmpty).toList();
    } catch (_) {
      // 音色文件写坏了不该让整章合成失败：忽略它，用内置的。
      return const [];
    }
  }

  static void save(List<TtsVoice> voices, {required List<TtsVoice> custom}) {
    final dir = Directory(joinPath([Paths.home, 'tts']))..createSync(recursive: true);
    final f = File(joinPath([dir.path, 'voices.json']));
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert([
          for (final v in custom)
            if (!v.builtin) v.toJson(),
        ]),
        flush: true);
    tmp.renameSync(f.path);
  }
}

String _genderOf(String raw) {
  final s = raw.toLowerCase().trim();
  if (s.contains('女') || s.contains('female') || s == 'f' || s == 'woman') {
    return 'female';
  }
  if (s.contains('男') || s.contains('male') || s == 'm' || s == 'man') {
    return 'male';
  }
  return 'neutral';
}

double _num(Object? v, double fallback) {
  if (v is num) return v.toDouble();
  return double.tryParse('$v') ?? fallback;
}
