/// 小米 MiMo 语音合成 / 声音克隆的端到端冒烟。
///
/// 假服务器校验的是**请求本身**：header 名、messages 结构、audio.voice 里
/// 传的到底是音色 id 还是 base64、克隆时模型有没有自动切到 voiceclone。
///
/// 用法（在 engine_dart 下）：
///   dart run tool/tts_mimo_smoke.dart
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

const sample = '''第二章 井水

雨停了。林知夏把窗推开，院子里那口井正往外冒着白气。

“你听见了吗？”沈砚站在门槛外，声音压得很低。

（那不是水声。）

“是有人在下面敲。”她说。''';

var requests = 0;
var inFlight = 0;
var maxInFlight = 0;
final bodies = <Map<String, dynamic>>[];
var headerKeys = <String>[];

Future<void> main() async {
  final root = Directory('${Directory.current.path}/.mimo-smoke');
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);
  final home = '${root.path}/home';
  final projects = '${root.path}/projects';
  Paths.homeOverride = home;
  Paths.projectsOverride = projects;
  Paths.ensureDirs();

  final ffmpeg = _findFfmpeg();
  if (ffmpeg == null) throw StateError('这个测试需要 ffmpeg 生成样本音频');
  saveFfmpegPath(ffmpeg: ffmpeg, ffprobe: _sibling(ffmpeg, 'ffprobe'), ffplay: _sibling(ffmpeg, 'ffplay'));

  final mp3 = '${root.path}/clip.mp3';
  final wav = '${root.path}/ref.wav';
  await Process.run(ffmpeg, ['-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1.2', '-q:a', '9', mp3]);
  await Process.run(ffmpeg, ['-y', '-f', 'lavfi', '-i', 'sine=frequency=330:duration=2', '-ar', '44100', wav]);
  final mp3B64 = base64Encode(File(mp3).readAsBytesSync());

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final raw = await utf8.decoder.bind(req).join();
    if (!req.uri.path.endsWith('/chat/completions')) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    requests++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    headerKeys.add('${req.headers.value('api-key') ?? ''}');
    final body = jsonDecode(raw) as Map<String, dynamic>;
    bodies.add(body);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    inFlight--;

    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode({
      'id': 'x',
      'model': body['model'],
      'choices': [
        {
          'index': 0,
          'message': {
            'role': 'assistant',
            'content': '',
            'audio': {'id': 'a', 'data': mp3B64, 'expires_at': null, 'transcript': null},
          },
          'finish_reason': 'stop',
        }
      ],
    }));
    await req.response.close();
  });
  final port = server.port;

  // 用真实的 mimo.json 声明，只把 base_url 指到本地
  final decl = jsonDecode(File('${Directory.current.path}/../engine/providers/mimo.json')
      .readAsStringSync()) as Map<String, dynamic>;
  decl['base_url'] = 'http://127.0.0.1:$port/v1';
  Directory('$home/providers').createSync(recursive: true);
  File('$home/providers/mimo.json').writeAsStringSync(jsonEncode(decl));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/MIMO_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'MIMO_API_KEY', 'key': 'sk-test'}));

  final registry = Registry(dirs: [...Paths.userProviderDirs.reversed], keyDir: Paths.keyDir, env: const {})
    ..reload();
  final store = ProjectStoreV2(projects);
  final project = store.create('MiMo 测试');
  final chapter = store.addChapter(project.id, '第二章 井水');
  store.writeChapter(project.id, chapter.id, sample);
  final p = store.get(project.id)!;
  p.characters.add(Character(id: 'c1', name: '林知夏', gender: '女'));
  p.characters.add(Character(id: 'c2', name: '沈砚', gender: '男'));
  store.save(p);

  final tts = TtsService(store: store, registry: registry);

  // ---- 1. 后端声明 ----
  final backends = tts.backends();
  final mimo = backends.where((b) => b.providerId == 'mimo').toList();
  _expect(mimo.length == 1, '识别出 mimo 后端');
  _expect(mimo.first.protocol == 'mimo-chat', '协议是 mimo-chat');
  _expect(mimo.first.models.length == 3, '三个模型：合成 / 克隆 / 设计');
  final cloneModel = mimo.first.models.where((m) => m.requiresSample).toList();
  _expect(cloneModel.isNotEmpty, '克隆模型被标为 requires_sample');
  _expect(cloneModel.first.concurrency == 1, '克隆并发为 1');

  // ---- 2. 预置音色合成 ----
  TtsCatalog.saveSettings(TtsSettings(
    provider: 'mimo',
    model: 'mimo-v2.5-tts',
    voice: '冰糖',
  ));
  var started = tts.startChapter(project.id, chapter.id);
  _expect(started['ok'] == true, '合成已启动：${started['message'] ?? started['code'] ?? ''}');
  final state = await _wait(tts, project.id, chapter.id);
  final segs = (state['segments'] as List).cast<Map<String, Object?>>();
  _expect(segs.every((s) => s['status'] == 'ok'), '全部合成成功');
  _expect(headerKeys.every((k) => k == 'sk-test'), '认证走 api-key 头');
  _expect(bodies.first['model'] == 'mimo-v2.5-tts', '模型名正确');
  final firstMsgs = (bodies.first['messages'] as List).cast<Map>();
  _expect(firstMsgs.any((m) => m['role'] == 'assistant' && '${m['content']}'.isNotEmpty),
      '待合成文本放在 assistant 消息里');
  _expect('${(bodies.first['audio'] as Map)['voice']}' == '冰糖', 'audio.voice 传的是预置音色 id');
  _expect(maxInFlight > 1, '预置音色可以并发（实测最大 $maxInFlight）');
  _expect(state['duration'] is num && (state['duration'] as num) > 0, '整章文件已拼接');

  // ---- 3. 克隆 ----
  final clone = TtsCatalog.addClone('测试男声', wav);
  _expect(File(clone.file).existsSync(), '参考音频已复制进 <home>/tts/clones');
  final cast = tts.ensureCast(project.id);
  cast.narrator = VoiceAssignment(voice: clone.id);
  tts.saveCastFor(project.id, cast.toJson());
  _expect(tts.concurrencyOf(tts.ensureCast(project.id)) == 1, '用克隆时并发降为 1');

  requests = 0;
  bodies.clear();
  maxInFlight = 0;
  started = tts.startChapter(project.id, chapter.id, force: true);
  _expect(started['ok'] == true, '克隆合成已启动');
  final cloneState = await _wait(tts, project.id, chapter.id);
  _expect((cloneState['segments'] as List).every((s) => (s as Map)['status'] == 'ok'),
      '克隆合成全部成功');

  final chapterBodies = bodies.where((b) =>
      (b['messages'] as List).any((m) => (m as Map)['role'] == 'assistant')).toList();
  final voiceOfNarration = bodies.firstWhere((b) {
    final msgs = (b['messages'] as List).cast<Map>();
    final text = msgs.where((m) => m['role'] == 'assistant').map((m) => '${m['content']}').join();
    return text.contains('雨停了');
  });
  _expect(voiceOfNarration['model'] == 'mimo-v2.5-tts-voiceclone', '旁白自动切到克隆模型');
  final voiceB64 = '${(voiceOfNarration['audio'] as Map)['voice']}';
  _expect(voiceB64.length > 1000 && !voiceB64.contains('clone:'), 'audio.voice 传的是 base64 样本');
  _expect(maxInFlight == 1, '克隆串行（实测最大 $maxInFlight）');
  _expect(chapterBodies.isNotEmpty, '克隆请求数 = ${chapterBodies.length}');

  // ---- 4. 试听（无项目上下文） ----
  final preview = await tts.previewGlobal(
    provider: 'mimo',
    model: 'mimo-v2.5-tts',
    voice: '茉莉',
    text: '灯芯晃了一下。',
  );
  _expect(preview['ok'] == true, '设置页试听可用：${preview['message'] ?? preview['path']}');

  await server.close(force: true);
  print('\n产物：${root.path}');
  print('MIMO SMOKE OK');
}

Future<Map<String, Object?>> _wait(TtsService tts, String pid, String cid) async {
  for (var i = 0; i < 300; i++) {
    final st = tts.chapterState(pid, cid);
    final prog = (st['progress'] as Map?) ?? const {};
    if (prog['running'] != true && st['running'] != true) {
      final phase = '${prog['phase'] ?? ''}';
      if (phase == 'error') throw StateError('合成失败：${prog['message']}');
      return st;
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
  throw StateError('合成超时');
}

void _expect(bool ok, String what) {
  if (!ok) throw StateError('断言失败：$what');
  print('  ✓ $what');
}

String? _findFfmpeg() {
  final found = locateFfmpeg(refresh: true);
  if (found.hasFfmpeg) return found.ffmpeg;
  for (final c in const [
    'D:/agame/ffmpeg-n9.0-latest-win64-gpl-9.0/bin/ffmpeg.exe',
    'C:/ffmpeg/bin/ffmpeg.exe',
  ]) {
    if (File(c).existsSync()) return c;
  }
  return null;
}

String _sibling(String exe, String base) {
  final dir = File(exe).parent.path;
  final p = '$dir${Platform.pathSeparator}$base${Platform.isWindows ? '.exe' : ''}';
  return File(p).existsSync() ? p : '';
}
