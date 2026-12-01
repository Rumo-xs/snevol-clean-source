/// TTS 的后端目录、全局设置、克隆音色。
///
/// 与「聊天模型」分开建模是刻意的：聊天按 token 计费、一次一问一答；
/// 语音按字符计费、有并发上限、音色是它的核心配置。
/// 把两者塞进同一个 `models` 数组，设置页就只能写成一张含糊的表 ——
/// 用户看不出「这条能不能合成声音」「并发几路」。
library;

import 'dart:convert';
import 'dart:io';

import 'llm.dart';
import 'paths.dart';
import 'tts_voice.dart';

class TtsPresetVoice {
  const TtsPresetVoice({
    required this.id,
    required this.label,
    this.gender = 'neutral',
  });

  final String id;
  final String label;
  final String gender;
}

class TtsModelSpec {
  const TtsModelSpec({
    required this.id,
    required this.label,
    this.hint = '',
    this.voices = const [],
    this.concurrency = 3,
    this.requiresSample = false,
    this.requiresPrompt = false,
  });

  final String id;
  final String label;
  final String hint;
  final List<TtsPresetVoice> voices;

  /// 上游允许的并发。声音克隆在 MiMo 上是 1 —— 不是我们保守，是接口限制。
  final int concurrency;

  /// voice 字段必须传音频样本的 base64。
  final bool requiresSample;

  /// 需要一条 user 消息描述音色（音色设计）。
  final bool requiresPrompt;
}

class TtsBackend {
  const TtsBackend({
    required this.providerId,
    required this.label,
    required this.protocol,
    required this.baseUrl,
    required this.models,
    this.path = '',
    this.formats = const ['mp3'],
    this.hasKey = false,
  });

  final String providerId;
  final String label;

  /// openai-speech（/audio/speech）或 mimo-chat（/chat/completions + base64）。
  final String protocol;
  final String baseUrl;
  final String path;
  final List<TtsModelSpec> models;
  final List<String> formats;
  final bool hasKey;

  TtsModelSpec? model(String id) {
    for (final m in models) {
      if (m.id == id) return m;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'provider': providerId,
        'label': label,
        'protocol': protocol,
        'base_url': baseUrl,
        'formats': formats,
        'has_key': hasKey,
        'models': [
          for (final m in models)
            {
              'id': m.id,
              'label': m.label,
              'hint': m.hint,
              'concurrency': m.concurrency,
              'requires_sample': m.requiresSample,
              'requires_prompt': m.requiresPrompt,
              'voices': [
                for (final v in m.voices)
                  {'id': v.id, 'label': v.label, 'gender': v.gender}
              ],
            },
        ],
      };
}

class TtsSettings {
  TtsSettings({
    this.provider = '',
    this.model = '',
    this.voice = '',
    this.voicePrompt = '',
    this.speed = 1.0,
  });

  String provider;
  String model;
  String voice;
  String voicePrompt;
  double speed;

  bool get configured => provider.isNotEmpty && model.isNotEmpty;

  Map<String, Object?> toJson() => {
        'provider': provider,
        'model': model,
        'voice': voice,
        'voice_prompt': voicePrompt,
        'speed': speed,
      };

  static TtsSettings fromJson(Map<String, Object?> j) => TtsSettings(
        provider: '${j['provider'] ?? ''}',
        model: '${j['model'] ?? ''}',
        voice: '${j['voice'] ?? ''}',
        voicePrompt: '${j['voice_prompt'] ?? ''}',
        speed: (j['speed'] is num) ? (j['speed'] as num).toDouble() : 1.0,
      );
}

class CloneVoice {
  CloneVoice({required this.name, required this.file, this.created = 0, this.format = 'wav'});

  final String name;
  final String file;
  final int created;
  final String format;

  String get id => 'clone:$name';

  Map<String, Object?> toJson() => {
        'name': name,
        'file': file,
        'created': created,
        'format': format,
      };

  static CloneVoice fromJson(Map<String, Object?> j) => CloneVoice(
        name: '${j['name'] ?? ''}',
        file: '${j['file'] ?? ''}',
        created: (j['created'] is num) ? (j['created'] as num).toInt() : 0,
        format: '${j['format'] ?? 'wav'}',
      );
}

class TtsCatalog {
  static String get _dir => joinPath([Paths.home, 'tts']);
  static String get settingsPath => joinPath([_dir, 'settings.json']);
  static String get clonesPath => joinPath([_dir, 'clones.json']);
  static String get cloneDir => joinPath([_dir, 'clones']);

  /// 全局默认（跨书）。单本书要用别的音色，改那本书的 cast.json。
  static TtsSettings loadSettings() {
    try {
      final f = File(settingsPath);
      if (!f.existsSync()) return TtsSettings();
      final data = jsonDecode(f.readAsStringSync());
      if (data is Map) return TtsSettings.fromJson(data.cast<String, Object?>());
    } catch (_) {}
    return TtsSettings();
  }

  static void saveSettings(TtsSettings s) {
    _write(settingsPath, s.toJson());
  }

  static List<CloneVoice> clones() {
    try {
      final f = File(clonesPath);
      if (!f.existsSync()) return const [];
      final data = jsonDecode(f.readAsStringSync());
      if (data is! List) return const [];
      return [
        for (final e in data)
          if (e is Map) CloneVoice.fromJson(e.cast<String, Object?>())
      ].where((c) => c.name.isNotEmpty && File(c.file).existsSync()).toList();
    } catch (_) {
      return const [];
    }
  }

  static CloneVoice? clone(String name) {
    for (final c in clones()) {
      if (c.name == name) return c;
    }
    return null;
  }

  /// 把用户选的音频复制进 `<home>/tts/clones/`。
  ///
  /// 不引用原路径：用户随时可能挪走那个文件，而这本书的配音应当还能重建。
  static CloneVoice addClone(String name, String srcPath) {
    final src = File(srcPath);
    if (!src.existsSync()) throw ArgumentError('找不到这个文件：$srcPath');
    final ext = srcPath.split('.').last.toLowerCase();
    if (ext != 'mp3' && ext != 'wav' && ext != 'm4a') {
      throw ArgumentError('参考音频只支持 mp3 / wav / m4a');
    }
    final size = src.lengthSync();
    if (size > 30 * 1024 * 1024) {
      throw ArgumentError('参考音频太大了（${(size / 1048576).toStringAsFixed(1)} MB），请控制在 30 MB 内');
    }
    final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|\s]'), '_');
    if (safe.trim().isEmpty) throw ArgumentError('名字不能为空');
    Directory(cloneDir).createSync(recursive: true);
    final target = joinPath([cloneDir, '$safe.$ext']);
    src.copySync(target);
    final list = clones().where((c) => c.name != name).toList()
      ..add(CloneVoice(
        name: name,
        file: target,
        created: DateTime.now().millisecondsSinceEpoch,
        format: ext == 'm4a' ? 'mp3' : ext,
      ));
    _write(clonesPath, [for (final c in list) c.toJson()]);
    return list.last;
  }

  static bool removeClone(String name) {
    final list = clones();
    final hit = list.where((c) => c.name == name).toList();
    if (hit.isEmpty) return false;
    try {
      File(hit.first.file).deleteSync();
    } catch (_) {}
    _write(clonesPath, [
      for (final c in list)
        if (c.name != name) c.toJson()
    ]);
    return true;
  }

  /// 扫描所有厂商，产出可用的 TTS 后端。
  ///
  /// 两条来源：
  /// 1. 厂商 json 里声明了 `tts` 段（MiMo 这种协议与聊天不同的）；
  /// 2. 老路径：OpenAI 兼容厂商 + 内置音色表（硅基流动 / OpenAI）。
  static List<TtsBackend> backends(Registry registry) {
    final out = <TtsBackend>[];
    for (final p in registry.all) {
      final raw = p.raw['tts'];
      if (raw is Map) {
        final models = <TtsModelSpec>[];
        for (final m in ((raw['models'] as List?) ?? const [])) {
          if (m is! Map) continue;
          final voices = <TtsPresetVoice>[];
          for (final v in ((m['voices'] as List?) ?? const [])) {
            if (v is Map) {
              voices.add(TtsPresetVoice(
                id: '${v['id'] ?? v['voice'] ?? ''}',
                label: '${v['label'] ?? v['id'] ?? ''}',
                gender: '${v['gender'] ?? 'neutral'}',
              ));
            } else if (v is String) {
              voices.add(TtsPresetVoice(id: v, label: v));
            }
          }
          models.add(TtsModelSpec(
            id: '${m['id'] ?? ''}',
            label: '${m['label'] ?? m['id'] ?? ''}',
            hint: '${m['hint'] ?? ''}',
            voices: voices,
            concurrency: (m['concurrency'] is num) ? (m['concurrency'] as num).toInt() : 3,
            requiresSample: m['requires_sample'] == true,
            requiresPrompt: m['requires_prompt'] == true,
          ));
        }
        out.add(TtsBackend(
          providerId: p.id,
          label: '${p.raw['label'] ?? p.id}',
          protocol: '${raw['protocol'] ?? 'openai-speech'}',
          baseUrl: p.baseUrl,
          path: '${raw['path'] ?? ''}',
          formats: [
            for (final f in ((raw['formats'] as List?) ?? const ['mp3'])) '$f'
          ],
          models: models,
          hasKey: registry.keyFor(p.id) != null,
        ));
        continue;
      }

      if (p.protocol != 'openai') continue;
      final own = builtinVoices.where((v) => v.provider == p.id).toList();
      if (own.isEmpty) continue;
      final byModel = <String, List<TtsVoice>>{};
      for (final v in own) {
        byModel.putIfAbsent(v.model, () => []).add(v);
      }
      out.add(TtsBackend(
        providerId: p.id,
        label: '${p.raw['label'] ?? p.id}',
        protocol: 'openai-speech',
        baseUrl: p.baseUrl,
        models: [
          for (final e in byModel.entries)
            TtsModelSpec(
              id: e.key,
              label: e.key,
              voices: [
                for (final v in e.value)
                  TtsPresetVoice(id: v.voice, label: v.label, gender: v.gender)
              ],
            ),
        ],
        hasKey: registry.keyFor(p.id) != null,
      ));
    }
    return out;
  }
}

void _write(String path, Object data) {
  final f = File(path);
  Directory(f.parent.path).createSync(recursive: true);
  final tmp = File('${f.path}.tmp');
  tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data), flush: true);
  tmp.renameSync(f.path);
}
