import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:snevol_engine/snevol_engine.dart';

const sample = '''第一章 试音

雨下了三天。

“你还要等多久？”沈砚问。''';

var requests = 0;
final bodies = <Map<String, dynamic>>[];

Future<void> main() async {
  final root = Directory('${Directory.current.path}/.tts-override');
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);
  Paths.homeOverride = '${root.path}/home';
  Paths.projectsOverride = '${root.path}/projects';
  Paths.ensureDirs();

  const ff = 'D:/agame/ffmpeg-n9.0-latest-win64-gpl-9.0/bin/ffmpeg.exe';
  if (!File(ff).existsSync()) throw StateError('需要 ffmpeg');
  saveFfmpegPath(ffmpeg: ff);
  final clip = '${root.path}/c.mp3';
  await Process.run(ff, ['-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1', '-q:a', '9', clip]);
  final bytes = File(clip).readAsBytesSync();

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final raw = await utf8.decoder.bind(req).join();
    if (!req.uri.path.endsWith('/audio/speech')) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    requests++;
    bodies.add(jsonDecode(raw) as Map<String, dynamic>);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    req.response.headers.contentType = ContentType('audio', 'mpeg');
    req.response.add(bytes);
    await req.response.close();
  });

  Directory('${Paths.home}/providers').createSync(recursive: true);
  File('${Paths.home}/providers/fake.json').writeAsStringSync(jsonEncode({
    'id': 'fake', 'label': '假语音', 'protocol': 'openai',
    'base_url': 'http://127.0.0.1:${server.port}/v1',
    'auth': {'type': 'bearer', 'key_ref': 'FAKE_API_KEY'},
    'models': [],
    'tts': {
      'protocol': 'openai-speech',
      'models': [
        {
          'id': 'fake-tts', 'label': '合成', 'concurrency': 3,
          'voices': [
            {'id': 'v1', 'label': '女一', 'gender': 'female'},
            {'id': 'v2', 'label': '男一', 'gender': 'male'},
          ],
        }
      ],
    },
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'k'}));

  final registry = Registry(
    dirs: [...Paths.userProviderDirs.reversed], keyDir: Paths.keyDir, env: const {})..reload();
  final store = ProjectStoreV2('${root.path}/projects');
  final p = store.create('覆盖测试');
  final ch = store.addChapter(p.id, '第一章 试音');
  store.writeChapter(p.id, ch.id, sample);
  final proj = store.get(p.id)!;
  proj.characters.add(Character(id: 'a', name: '沈砚', gender: '男'));
  store.save(proj);

  final tts = TtsService(store: store, registry: registry);
  TtsCatalog.saveSettings(TtsSettings(provider: 'fake', model: 'fake-tts', voice: 'v1'));

  // 1) 整章合成
  final started = tts.startChapter(p.id, ch.id, force: true);
  print('startChapter => $started');
  final cast0 = tts.ensureCast(p.id);
  print('cast => ${cast0.provider}/${cast0.model} narrator=${cast0.narrator.voice}');
  print('backends => ${tts.backends().map((b) => '${b.providerId}:${b.models.length}:${b.hasKey}').toList()}');
  await _wait(tts, p.id, ch.id);
  final base = bodies.length;
  final dbg = tts.chapterState(p.id, ch.id);
  print('progress => ${dbg['progress']}');
  print('segments => ${(dbg['segments'] as List).map((s) => '${(s as Map)['index']}:${s['status']}:${s['error']}').toList()}');
  print('整章段数=$base 请求=$requests');
  _expect(base >= 3, '至少三段');

  // 2) 段级换音色
  bodies.clear();
  final r1 = await tts.runSegment(p.id, ch.id, 0, voice: 'v2');
  _expect(r1['ok'] == true, '段级换音色成功');
  _expect(bodies.last['voice'] == 'v2', '请求里用了 v2（实际 ${bodies.last['voice']}）');
  var st = tts.chapterState(p.id, ch.id);
  var seg0 = (st['segments'] as List).cast<Map>().firstWhere((s) => s['index'] == 0);
  _expect('${seg0['voice']}' == 'v2', 'manifest 记住了段级音色');
  _expect('${seg0['text']}' == '雨下了三天。', '原文没被改动');

  // 3) 段级改读音
  bodies.clear();
  final r2 = await tts.runSegment(p.id, ch.id, 0, ttsText: '雨下了三千天。');
  _expect(r2['ok'] == true, '改读音成功');
  _expect('${bodies.last['input']}' == '雨下了三千天。', '请求里用的是改过的文本');
  st = tts.chapterState(p.id, ch.id);
  seg0 = (st['segments'] as List).cast<Map>().firstWhere((s) => s['index'] == 0);
  _expect('${seg0['tts_text']}' == '雨下了三千天。', 'manifest 记住了读音');
  _expect('${seg0['voice']}' == 'v2', '换音色没有被读音操作冲掉');

  // 4) 整章重配：覆盖必须保住，且这一段不重新请求（hash 未变）
  bodies.clear();
  tts.startChapter(p.id, ch.id, force: false);
  await _wait(tts, p.id, ch.id);
  print('整章补缺请求=${bodies.length}');
  _expect(bodies.isEmpty, '全部命中缓存（覆盖计入 hash）');
  st = tts.chapterState(p.id, ch.id);
  seg0 = (st['segments'] as List).cast<Map>().firstWhere((s) => s['index'] == 0);
  _expect('${seg0['voice']}' == 'v2', '整章重配后段级音色仍在');

  // 5) 清掉覆盖 → 回到角色默认
  bodies.clear();
  await tts.runSegment(p.id, ch.id, 0, clearVoice: true, clearText: true);
  st = tts.chapterState(p.id, ch.id);
  seg0 = (st['segments'] as List).cast<Map>().firstWhere((s) => s['index'] == 0);
  _expect('${seg0['voice'] ?? ''}'.isEmpty, '音色覆盖已清除');
  _expect('${seg0['tts_text'] ?? ''}'.isEmpty, '读音覆盖已清除');
  _expect('${bodies.last['input']}' == '雨下了三天。', '回到原文朗读');

  await server.close(force: true);
  print('OVERRIDE SMOKE OK');
}

Future<void> _wait(TtsService tts, String pid, String cid) async {
  for (var i = 0; i < 200; i++) {
    final st = tts.chapterState(pid, cid);
    final prog = (st['progress'] as Map?) ?? const {};
    if (prog['running'] != true && st['running'] != true) return;
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
  throw StateError('超时');
}

void _expect(bool ok, String what) {
  if (!ok) throw StateError('断言失败：$what');
  print('  ✓ $what');
}
