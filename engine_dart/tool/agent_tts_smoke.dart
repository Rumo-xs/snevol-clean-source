/// Agent 工具级端到端：直接调 `Tools.execute`，走的就是 Agent 拿到的那批工具。
///
/// 不经过模型，验的是"工具真的能做事"：返回的是人话、副作用真的落盘、
/// 整本串行、导出路径存在。模型会不会选对工具是另一回事，这里先把底层钉住。
///
/// 用法（在 engine_dart 下）：dart run tool/agent_tts_smoke.dart
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

const ch1 = '''第一章 退潮

雨下了三天。林知夏站在窗前。

“你还要等多久？”沈砚问。''';

const ch2 = '''第二章 井水

井里传来两声闷响。

（不是水声。）''';

var requests = 0;

Future<void> main() async {
  final root = Directory('${Directory.current.path}/.agent-tts');
  if (root.existsSync()) root.deleteSync(recursive: true);
  root.createSync(recursive: true);
  Paths.homeOverride = '${root.path}/home';
  Paths.projectsOverride = '${root.path}/projects';
  Paths.ensureDirs();

  final ffmpeg = _findFfmpeg();
  if (ffmpeg == null) throw StateError('需要 ffmpeg');
  saveFfmpegPath(ffmpeg: ffmpeg, ffprobe: _sibling(ffmpeg, 'ffprobe'), ffplay: _sibling(ffmpeg, 'ffplay'));
  final mp3 = '${root.path}/clip.mp3';
  await Process.run(ffmpeg, ['-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1', '-q:a', '9', mp3]);
  final mp3Bytes = File(mp3).readAsBytesSync();

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    await utf8.decoder.bind(req).join();
    if (!req.uri.path.endsWith('/audio/speech')) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    requests++;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    req.response.headers.contentType = ContentType('audio', 'mpeg');
    req.response.add(mp3Bytes);
    await req.response.close();
  });
  final port = server.port;

  // 假厂商：声明 tts 段，走 openai-speech
  Directory('${Paths.home}/providers').createSync(recursive: true);
  File('${Paths.home}/providers/fake.json').writeAsStringSync(jsonEncode({
    'id': 'fake',
    'label': '假语音',
    'protocol': 'openai',
    'base_url': 'http://127.0.0.1:$port/v1',
    'auth': {'type': 'bearer', 'key_ref': 'FAKE_API_KEY'},
    'models': [],
    'tts': {
      'protocol': 'openai-speech',
      'models': [
        {
          'id': 'fake-tts',
          'label': '测试合成',
          'voices': [
            {'id': 'v1', 'label': '测试女声', 'gender': 'female'},
            {'id': 'v2', 'label': '测试男声', 'gender': 'male'},
            {'id': 'v3', 'label': '测试女声二', 'gender': 'female'},
          ],
          'concurrency': 3,
        },
        {
          'id': 'fake-clone',
          'label': '测试克隆',
          'voices': [],
          'concurrency': 1,
          'requires_sample': true,
        },
      ],
    },
  }));
  Directory(Paths.keyDir).createSync(recursive: true);
  File('${Paths.keyDir}/FAKE_API_KEY.json')
      .writeAsStringSync(jsonEncode({'ref': 'FAKE_API_KEY', 'key': 'k'}));

  final registry = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: const {},
  )..reload();
  final store = ProjectStoreV2('${root.path}/projects');
  final project = store.create('Agent 有声测试');
  final c1 = store.addChapter(project.id, '第一章 退潮');
  final c2 = store.addChapter(project.id, '第二章 井水');
  store.writeChapter(project.id, c1.id, ch1);
  store.writeChapter(project.id, c2.id, ch2);
  final p = store.get(project.id)!;
  p.characters.add(Character(id: 'a', name: '林知夏', gender: '女'));
  p.characters.add(Character(id: 'b', name: '沈砚', gender: '男'));
  store.save(p);

  final tts = TtsService(store: store, registry: registry);
  final tools = Tools(store, tts: tts);

  // ---- 0. 工具确实在给模型的那份清单里 ----
  final names = [
    for (final t in tools.schemaList) '${((t['function'] as Map))['name']}'
  ];
  for (final n in ['tts_status', 'tts_cast', 'tts_synthesize', 'tts_export', 'tts_setup']) {
    _expect(names.contains(n), 'schemaList 含 $n');
  }

  // ---- 1. 状态：还没配引擎时要说清「缺什么」 ----
  var out = await tools.execute(project.id, 'tts_status', {});
  print('\n[tts_status]\n$out\n');
  _expect(out.contains('引擎'), '状态里有引擎行');
  _expect(out.contains('章节'), '状态里有章节统计');

  // ---- 2. 配置：切全局引擎 ----
  out = await tools.execute(project.id, 'tts_setup', {'action': 'show'});
  _expect(out.contains('可用后端'), 'tts_setup show 列出后端');
  out = await tools.execute(project.id, 'tts_setup',
      {'action': 'backend', 'provider': 'fake', 'model': 'fake-tts', 'voice': 'v2'});
  print('\n[tts_setup backend] $out');
  _expect(out.contains('已把全局语音引擎设为'), '切换全局引擎成功');

  // ---- 3. 配音表 ----
  out = await tools.execute(project.id, 'tts_cast', {'action': 'auto'});
  print('\n[tts_cast auto] $out');
  _expect(out.contains('林知夏'), '自动分配覆盖到角色');
  out = await tools.execute(project.id, 'tts_cast', {'action': 'list'});
  _expect(out.contains('旁白'), 'tts_cast list 有旁白');

  // ---- 4. 单章合成 ----
  out = await tools.execute(project.id, 'tts_synthesize', {'chapter_id': c1.id});
  print('\n[tts_synthesize chapter] $out');
  _expect(out.contains('已开始合成'), '单章已启动');
  await _waitChapter(tts, project.id, c1.id);
  final st1 = tts.chapterState(project.id, c1.id);
  _expect('${st1['audio']}'.isNotEmpty, '第一章整章音频已生成');

  // ---- 5. 整本合成（串行） ----
  out = await tools.execute(project.id, 'tts_synthesize', {'scope': 'book'});
  print('\n[tts_synthesize book] $out');
  _expect(out.contains('整本'), '整本已启动');
  await _waitBook(tts, project.id);
  final st2 = tts.chapterState(project.id, c2.id);
  _expect('${st2['audio']}'.isNotEmpty, '第二章也被合成（整本遍历到）');
  final bp = tts.bookProgress(project.id);
  _expect(bp['running'] == false, '整本任务已收尾');
  _expect(bp['done'] == 2, '整本进度 2/2');

  // ---- 6. 导出 ----
  out = await tools.execute(project.id, 'tts_export', {'scope': 'book'});
  print('\n[tts_export book] $out');
  _expect(out.contains('已导出'), '导出整本成功');
  final path = RegExp(r'已导出整本：(.+?)（').firstMatch(out)?.group(1)?.trim() ?? '';
  _expect(path.isNotEmpty && File(path).existsSync(), '导出文件确实存在：$path');

  // ---- 7. 克隆：加 → 用 → 删 ----
  out = await tools.execute(project.id, 'tts_setup',
      {'action': 'clone_add', 'name': '测试声', 'path': mp3});
  print('\n[tts_setup clone_add] $out');
  _expect(out.contains('clone:测试声'), '克隆音色 id 正确');
  out = await tools.execute(project.id, 'tts_cast',
      {'action': 'set', 'character': '林知夏', 'voice': 'clone:测试声'});
  _expect(out.contains('clone:测试声'), '克隆音色可以分配给角色');
  _expect(tts.concurrencyOf(tts.ensureCast(project.id)) == 1, '用克隆时并发降为 1');
  out = await tools.execute(project.id, 'tts_setup',
      {'action': 'clone_remove', 'name': '测试声'});
  _expect(out.contains('已删除'), '删除克隆成功');

  // ---- 8. 状态里能看到整本结果 ----
  out = await tools.execute(project.id, 'tts_status', {});
  _expect(out.contains('已有整章音频 2'), '状态统计已配音章节数');

  await server.close(force: true);
  print('\n请求总数：$requests');
  print('AGENT TTS SMOKE OK');
}

Future<void> _waitChapter(TtsService tts, String pid, String cid) async {
  for (var i = 0; i < 240; i++) {
    final st = tts.chapterState(pid, cid);
    final prog = (st['progress'] as Map?) ?? const {};
    if (prog['running'] != true && st['running'] != true) return;
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
  throw StateError('章节合成超时');
}

Future<void> _waitBook(TtsService tts, String pid) async {
  for (var i = 0; i < 300; i++) {
    final p = tts.bookProgress(pid);
    if (p['running'] != true) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('整本合成超时');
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
