import 'dart:convert';
import 'dart:io';
import 'package:snevol_engine/snevol_engine.dart';

void main() async {
  Paths.homeOverride = '<APP_ROOT>/.runtime';
  Paths.assetsRoot = '<APP_ROOT>/engine';
  Paths.projectsOverride = '<APP_ROOT>/project';

  final registry = Registry(
    dirs: [...Paths.userProviderDirs.reversed],
    keyDir: Paths.keyDir,
    env: Platform.environment,
  )..reload();
  final usage = UsageLog('${Paths.data}/usage.jsonl');
  final llm = LlmClient(registry: registry, usage: usage);
  final store = ProjectStoreV2('<APP_ROOT>/project');
  final tts = TtsService(store: store, registry: registry);

  const pid = '赘门';
  const cid = 'ch001';

  // ---- ① 定声音：给三个角色各试一句（真实云调用，落 preview）----
  stdout.writeln('== ① 角色试音 ==');
  final sw = Stopwatch()..start();
  for (final name in ['旁白', '陆昭', '裴令仪']) {
    final t0 = Stopwatch()..start();
    final err = await _castStepAudition(tts, store, pid, name);
    t0.stop();
    final dir = Directory(joinPath([Paths.data, 'audio', 'preview']));
    // preview 落在项目 audio/preview
    final pdir = Directory(joinPath([store.root, pid, 'audio', 'preview']));
    File? f;
    if (pdir.existsSync()) {
      final all = pdir.listSync().whereType<File>().toList()
        ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
      if (all.isNotEmpty) f = all.first;
    }
    stdout.writeln('  $name ${err == null ? "OK" : "FAIL($err)"} '
        '${t0.elapsed.inMilliseconds}ms'
        '${f == null ? "" : " · ${f.lengthSync()} B"}');
    if (err != null) stdout.writeln('    ↳ $err');
  }
  sw.stop();
  stdout.writeln('  试音合计 ${sw.elapsed.inSeconds}s');

  // ---- ② 开跑：整章合成 ----
  stdout.writeln('== ② 合成 ch001 ==');
  final cast = tts.ensureCast(pid);
  stdout.writeln('  cast: ${cast.provider}/${cast.model} '
      'narrator=${cast.narrator.voice} roles=${cast.characters.map((k, v) => MapEntry(k, v.voice))}');
  final st0 = tts.startChapter(pid, cid, force: true);
  stdout.writeln('  start: $st0');
  final sw2 = Stopwatch()..start();
  while (true) {
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final st = tts.chapterState(pid, cid);
    final prog = (st['progress'] as Map?) ?? const {};
    if (prog['running'] != true && st['running'] != true) break;
    if (sw2.elapsed > const Duration(minutes: 8)) throw StateError('超时');
  }
  sw2.stop();
  final s1 = tts.chapterState(pid, cid);
  final segs = (s1['segments'] as List).cast<Map>();
  final okN = segs.where((s) => s['status'] == 'ok').length;
  final badN = segs.where((s) => s['status'] == 'error').length;
  stdout.writeln('  ${sw2.elapsed.inSeconds}s  ok=$okN/${segs.length}  fail=$badN');
  stdout.writeln('  整章 ${s1['audio']}  ${(s1['duration'] as num).toStringAsFixed(1)}s');
  for (final b in segs.where((s) => s['status'] == 'error').take(3)) {
    stdout.writeln('    ↳ ${b['index']} ${b['error']}');
  }

  // ---- ③ 段级覆盖：给第 0 段换一个音色 ----
  stdout.writeln('== ③ 段级覆盖 ==');
  final before = (segs.first['file'] as String);
  final r = await tts.runSegment(pid, cid, 0, voice: _otherVoice(cast, segs.first));
  stdout.writeln('  ${r['ok'] == true ? "OK" : "FAIL"} · ${r['message'] ?? ""}');
  final seg0 = (tts.chapterState(pid, cid)['segments'] as List)
      .cast<Map>().firstWhere((s) => s['index'] == 0);
  stdout.writeln('  覆盖音色=${seg0['voice']}  文件 ${before} -> ${seg0['file']}');

  // ---- ④ 导出 EPUB ----
  stdout.writeln('== ④ 导出 ==');
  final contents = {
    for (final c in store.get(pid)!.ordered()) c.id: store.readChapter(pid, c.id),
  };
  final bytes = buildEpub(store.get(pid)!, contents, bookDir: store.root + '/' + pid);
  final out = File(joinPath([store.root, pid, 'audio', 'exports', '赘门.epub']))
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes, flush: true);
  stdout.writeln('  ${out.path}  ${out.lengthSync()} B');
  print('VERIFY DONE');
}

String _otherVoice(TtsCast cast, Map seg) {
  // 换一个与当前不同的音色（从后端音色表里取第一个不同的）
  final cur = '${seg['voice'] ?? cast.narrator.voice}';
  for (final v in const ['anna', 'bella', 'claire', 'mimo_default', 'alex']) {
    if (v != cur) return v;
  }
  return 'mimo_default';
}

/// 角色试音：拿该角色在正文里的第一句台词，用他当前音色调 preview
Future<String?> _castStepAudition(TtsService tts, StoreApi store, String pid, String speaker) async {
  final text = store.readChapter(pid, 'ch001');
  final segs = parseSpeech(text, characters: const []);
  String line = '';
  for (final s in segs) {
    if (s.speaker == speaker && s.text.trim().isNotEmpty) {
      line = s.text.trim();
      break;
    }
  }
  if (line.isEmpty) {
    line = speaker == '旁白' ? '风从窗缝里钻进来，灯芯晃了一下。' : '$speaker：别急，先把话说清楚。';
  }
  if (line.length > 40) line = line.substring(0, 40);

  final cast = tts.ensureCast(pid);
  Object? row;
  if (speaker == '旁白') {
    row = cast.narrator;
  } else {
    row = cast.characters[speaker];
  }
  final voice = row is VoiceAssignment ? row.voice : '';
  if (voice.isEmpty) return '没有音色';

  final audio = await synthCloud(
    registry: tts.registry,
    providerId: cast.provider,
    model: cast.model,
    voice: voice,
    text: line,
    speed: 1.0,
  );
  final dir = Directory(joinPath([store.root, pid, 'audio', 'preview']))
    ..createSync(recursive: true);
  final f = File(joinPath([dir.path, 'audition-${Uri.encodeComponent(speaker)}.mp3']))
    ..writeAsBytesSync(audio.bytes, flush: true);
  stdout.writeln('    台词：${line.length > 24 ? line.substring(0, 24) : line}');
  stdout.writeln('    文件：${f.path} ${f.lengthSync()}B');
  return null;
}
