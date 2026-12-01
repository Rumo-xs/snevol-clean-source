/// 有声小说 TTS 的端到端冒烟测试。
///
/// 不需要真云服务：起一个本地假 /audio/speech，返回真实 mp3 字节，
/// 其余链路（切句 → 分配音色 → 逐段合成 → 缓存 → ffmpeg 拼接 → 导出）
/// 全部走真实代码。这是唯一能在 CI/本机反复跑的方式 ——
/// 拿真 key 每跑一次就是一笔钱，而且 TTS 上游不稳定，失败原因会被搅在一起。
///
/// 用法（在 engine_dart 下）：
///   dart run tool/tts_smoke.dart
/// 可选：
///   SNEVOL_SMOKE_FFMPEG=D:/path/to/ffmpeg.exe
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:snevol_engine/snevol_engine.dart';

const sample = '''第一章 退潮

雨下了整整三天。林知夏站在窗前，看着院子里那口井。

“你还要等到什么时候？”沈砚把伞收起来，靠在门边。

林知夏没有回头。“等到水退下去。”

（她其实知道，水不会再退了。）

沈砚沉默了一会儿，忽然笑了：“那就等。”

他把伞立在墙角，转身进了屋。''';

Future<void> main() async {
  final root = Directory('${Directory.current.path}/.tts-smoke');
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);

  final home = '${root.path}/home';
  final projects = '${root.path}/projects';
  Paths.homeOverride = home;
  Paths.projectsOverride = projects;
  Paths.ensureDirs();

  final ffmpeg = _findFfmpeg();
  if (ffmpeg != null) {
    saveFfmpegPath(ffmpeg: ffmpeg, ffprobe: _sibling(ffmpeg, 'ffprobe'), ffplay: _sibling(ffmpeg, 'ffplay'));
    print('ffmpeg = $ffmpeg');
  } else {
    print('!! 没找到 ffmpeg：整章拼接与时长会被跳过（逐段仍可验证）');
  }

  final fixture = '${root.path}/clip.mp3';
  if (ffmpeg != null) {
    final r = await Process.run(ffmpeg, [
      '-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1.2',
      '-q:a', '9', fixture,
    ]);
    if (r.exitCode != 0) throw StateError('生成测试音频失败：${r.stderr}');
  } else {
    throw StateError('这个测试需要 ffmpeg 生成 mp3 样本');
  }
  final clipBytes = File(fixture).readAsBytesSync();

  var requests = 0;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    if (req.uri.path.endsWith('/audio/speech')) {
      requests++;
      // 少量延迟，让并发与进度轮询真的跑起来
      await Future<void>.delayed(const Duration(milliseconds: 25));
      req.response.headers.contentType = ContentType('audio', 'mpeg');
      req.response.add(clipBytes);
      await req.response.close();
      return;
    }
    req.response.statusCode = 404;
    req.response.write('{"detail":"not found","body":${jsonEncode(body)}}');
    await req.response.close();
  });
  final port = server.port;

  // 假厂商：OpenAI 兼容，声明一个 tts 模型
  Directory('$home/providers').createSync(recursive: true);
  File('$home/providers/fake.json').writeAsStringSync(jsonEncode({
    'id': 'fake',
    'label': '假 TTS',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:$port/v1',
    'auth': {'type': 'bearer', 'key_ref': 'FAKE_API_KEY'},
    'models': [
      {'id': 'fake-tts', 'caps': ['tts']}
    ],
    'tts_default_model': 'fake-tts',
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'test'}));

  // 音色目录（自定义音色也是走真实读取路径）
  Directory('$home/tts').createSync(recursive: true);
  File('$home/tts/voices.json').writeAsStringSync(jsonEncode([
    {'provider': 'fake', 'model': 'fake-tts', 'voice': 'v1', 'label': '测试女声', 'gender': 'female'},
    {'provider': 'fake', 'model': 'fake-tts', 'voice': 'v2', 'label': '测试男声', 'gender': 'male'},
    {'provider': 'fake', 'model': 'fake-tts', 'voice': 'v3', 'label': '测试女声二', 'gender': 'female'},
  ]));

  final registry = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: const {},
  )..reload();

  final store = ProjectStoreV2(projects);
  final project = store.create('冒烟测试书');
  final chapter = store.addChapter(project.id, '第一章 退潮');
  store.writeChapter(project.id, chapter.id, sample);

  // 角色卡：让切句能把名字认出来
  final p = store.get(project.id)!;
  p.characters.add(Character(id: 'c1', name: '林知夏', gender: '女'));
  p.characters.add(Character(id: 'c2', name: '沈砚', gender: '男'));
  store.save(p);

  final tts = TtsService(store: store, registry: registry);

  // ---- 1. 切句 ----
  final script = tts.script(project.id, chapter.id);
  final segs = (script['segments'] as List).cast<Map<String, Object?>>();
  print('\n== 切句 ==');
  for (final s in segs) {
    print('${s['index']} [${s['kind']}] ${s['speaker']}: ${s['text']}');
  }
  _expect(segs.isNotEmpty, '切句不为空');
  _expect(segs.any((s) => s['speaker'] == '林知夏'), '认出林知夏');
  _expect(segs.any((s) => s['speaker'] == '沈砚'), '认出沈砚（含说话人后置）');
  _expect(segs.any((s) => s['kind'] == 'inner'), '识别内心独白');

  // ---- 2. 合成 ----
  final started = tts.startChapter(project.id, chapter.id);
  _expect(started['ok'] == true, '合成已启动：${started['message'] ?? ''}');
  await _wait(tts, project.id, chapter.id);

  var state = tts.chapterState(project.id, chapter.id);
  final manifest = (state['segments'] as List).cast<Map<String, Object?>>();
  print('\n== 合成结果 ==');
  for (final s in manifest) {
    print('${s['index']} ${s['status']} ${s['speaker']} ${s['dur']}s ${s['path']}');
  }
  _expect(manifest.length == segs.length, '段数一致 ${manifest.length}/${segs.length}');
  _expect(manifest.every((s) => s['status'] == 'ok'), '全部合成成功');
  _expect(manifest.every((s) => '${s['path']}'.isNotEmpty), '每段都有文件');
  _expect(requests == segs.length, '请求数 = 段数（$requests）');

  final audio = '${state['audio'] ?? ''}';
  print('\n整章文件：$audio  时长=${state['duration']}s');
  _expect(audio.isNotEmpty && File(audio).existsSync(), '整章 mp3 已生成');
  _expect((state['duration'] as num) > 0, '整章时长可探测');

  // ---- 3. 缓存：再跑一次不该再打上游 ----
  final before = requests;
  final again = tts.startChapter(project.id, chapter.id);
  _expect(again['ok'] == true, '二次合成已启动');
  await _wait(tts, project.id, chapter.id);
  _expect(requests == before, '二次合成全部命中缓存（新增请求 ${requests - before}）');

  // ---- 4. 单段重试 ----
  final retry = await tts.runSegment(project.id, chapter.id, 0);
  _expect(retry['ok'] == true, '单段重试成功：${retry['message'] ?? ''}');
  _expect(requests == before + 1, '单段重试只打一次上游');

  // ---- 5. 导出 ----
  final chExport = await tts.exportChapter(project.id, chapter.id);
  print('\n导出本章：${chExport['path'] ?? chExport['message']}');
  _expect(chExport['ok'] == true, '导出本章成功');

  final bookExport = await tts.exportBook(project.id);
  print('导出整本：${bookExport['path'] ?? bookExport['message']}');
  _expect(bookExport['ok'] == true, '导出整本成功');

  final cast = tts.ensureCast(project.id);
  print('\n配音表：旁白=${cast.narrator.voice} 角色=${cast.characters.map((k, v) => MapEntry(k, v.voice))}');
  _expect(cast.narrator.voice.isNotEmpty, '旁白有音色');
  _expect(cast.characters.containsKey('林知夏'), '林知夏被自动分配音色');
  _expect(cast.characters.containsKey('沈砚'), '沈砚被自动分配音色');
  _expect(cast.characters['林知夏']!.voice != cast.narrator.voice, '角色没有和旁白撞音');

  await server.close(force: true);
  print('\n产物目录：${root.path}');
  print('SMOKE OK');
}

Future<void> _wait(TtsService tts, String pid, String cid) async {
  for (var i = 0; i < 200; i++) {
    final st = tts.chapterState(pid, cid);
    final prog = (st['progress'] as Map?) ?? const {};
    if (prog['running'] != true && st['running'] != true) {
      final phase = '${prog['phase'] ?? ''}';
      if (phase == 'error') throw StateError('合成失败：${prog['message']}');
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('合成超时');
}

void _expect(bool ok, String what) {
  if (!ok) throw StateError('断言失败：$what');
  print('  ✓ $what');
}

String? _findFfmpeg() {
  final env = Platform.environment['SNEVOL_SMOKE_FFMPEG'];
  if (env != null && File(env).existsSync()) return env;
  final found = locateFfmpeg(refresh: true);
  if (found.hasFfmpeg) return found.ffmpeg;
  for (final cand in const [
    'D:/agame/ffmpeg-n9.0-latest-win64-gpl-9.0/bin/ffmpeg.exe',
    'C:/ffmpeg/bin/ffmpeg.exe',
  ]) {
    if (File(cand).existsSync()) return cand;
  }
  return null;
}

String _sibling(String exe, String base) {
  final dir = File(exe).parent.path;
  final p = '$dir${Platform.pathSeparator}$base${Platform.isWindows ? '.exe' : ''}';
  return File(p).existsSync() ? p : '';
}

// ignore: unused_element
Uint8List _bytes(List<int> b) => Uint8List.fromList(b);
