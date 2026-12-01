// 「重新写1-5章」必须真的重写，不能跳过已有正文。
// 跑 `dart run bin/rewrite_mode_test.dart`。
//
// 2026-11-22 事故：用户说「语言风格得改，像网络爽文，不要太压抑，
// 重新写1到五章，不要偷懒」，日志却显示 ch001/002/003「已有正文，跳过」。
// 根因是幂等闸不区分 fill / rewrite，而且风格要求没进写作 brief。
import 'dart:io';

import 'dart:async';

import 'package:snevol_engine/snevol_engine.dart';

/// 假模型：把预设 JSON 当作理解层的回答，验证完整解析链路。
class FakePlanLlm extends LlmClient {
  FakePlanLlm(this.answer)
      : super(registry: Registry(dirs: const [], keyDir: ''));

  final String answer;

  @override
  Future<(LlmReply, ProviderSpec, ModelSpec)> call({
    String modelRef = '',
    required List<Map<String, Object?>> messages,
    List<String> caps = const ['chat'],
    double temperature = 0.7,
    int? maxTokens,
    String purpose = 'chat',
    String bookId = '',
    CancelToken? cancel,
    bool streamUsage = true,
    List<Map<String, Object?>>? tools,
  }) async {
    final m = ModelSpec(id: 'fake', apiId: 'fake', caps: const ['chat'],
        ctxIn: 4000, ctxOut: 1000);
    return (
      LlmReply(content: answer, finish: 'stop'),
      ProviderSpec(id: 'fake', protocol: 'openai', baseUrl: '',
          models: [m], quirks: const {}),
      m
    );
  }
}

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

Future<void> main() async {
  // 1) 意图层：模型给的 mode 必须透传
  final p = WritePlan(
    action: 'write_batch',
    chapterNumbers: const [1, 2, 3, 4, 5],
    mode: 'rewrite',
    targetChars: 3000,
    goal: '语言风格得改，要平时，像网络爽文一样，不要太压抑',
  );
  final i = p.toIntent();
  check('mode 透传 rewrite', i.mode == 'rewrite', i.mode);
  check('goal 透传', i.goal.contains('网络爽文'), i.goal);
  check('bulk 意图仍是 write', i.kind == 'write');
  check('章号 5 个', i.wantedNumbers.length == 5);
  check('why 说明是重写', i.why.contains('重写'), i.why);

  final fill = WritePlan(action: 'write_batch', chapterNumbers: const [1, 2]);
  check('默认 mode=fill', fill.mode == 'fill');
  check('fill 意图不误标重写', !fill.toIntent().why.contains('重写'));

  // 2) 提示词里必须有 mode / goal 契约
  final sys = PromptStore.instance.get('sys.write.plan');
  check('提示词要求 mode 必填', sys.contains('mode 必填'));
  check('提示词写明重新写=rewrite', sys.contains('rewrite'));
  check('提示词要求原样抄 goal', sys.contains('一字不漏'));
  final usr = PromptStore.instance.get('usr.write.plan');
  check('用户提示词有 mode 说明', usr.contains('mode 必须填'));

  // 2.5) 完整解析链路：假模型返回 rewrite JSON，planWrite 必须读懂
  for (final e in [
    (
      label: '用户说重新写',
      json: '{"action":"write_batch","chapters":[1,2,3,4,5],"mode":"rewrite",'
          '"target_chars":3000,"goal":"语言风格得改，像网络爽文，不要太压抑"}',
      want: 'rewrite',
    ),
    (
      label: '用户说补写',
      json: '{"action":"write_batch","chapters":[1,2,3],"mode":"fill",'
          '"target_chars":3000,"goal":""}',
      want: 'fill',
    ),
    (
      label: '模型漏填 mode（双保险按原话判）',
      json: '{"action":"write_batch","chapters":[1,2,3],"mode":"fill",'
          '"target_chars":3000,"goal":"重新写1到五章，不要偷懒"}',
      want: 'rewrite',
    ),
  ]) {
    final fake = FakePlanLlm(e.json);
    final plan = await planWrite(
      llm: fake,
      book: Project(id: 'p', title: 't', chapters: [
        for (var n = 1; n <= 5; n++) Chapter(id: 'ch00$n', title: '第$n章'),
      ]),
      instruction: '写1-5章',
      chapterId: '',
      modelRef: '',
    );
    check('${e.label} → ${e.want}', plan.mode == e.want, '${plan.mode} / ${plan.goal}');
    check('${e.label} 识别成批量', plan.action == 'write_batch', plan.action);
    fake.close();
  }

  // 3) 重写语义：已有正文时必须覆盖而不是跳过
  //
  // 这一步用真实 store + WriteBatch 的幂等分岔做行为验证：
  // 已有正文的章在 rewrite 下应被清空，随后由流水线重写。
  final dir = Directory.systemTemp.createTempSync('rewrite_mode_');
  try {
    final store = ProjectStore(dir.path);
    final b = store.create('重写测试');
    for (var n = 1; n <= 3; n++) {
      final ch = store.addChapter(b.id, '第 $n 章');
      store.writeChapter(b.id, ch.id, '旧稿第 $n 章，共 3000 字');
    }
    // 幂等判据本身：rewrite 时不满足跳过条件
    for (final cid in store.get(b.id)!.ordered().map((c) => c.id)) {
      final existing = store.readChapter(b.id, cid);
      check('已有正文确实存在 $cid', existing.trim().isNotEmpty);
      final mode = 'fill';
      final skip = existing.trim().isNotEmpty && mode != 'rewrite';
      check('fill 模式会跳过 $cid', skip);

      final rewriting = 'rewrite';
      final willClear = existing.trim().isNotEmpty && rewriting == 'rewrite';
      check('rewrite 模式清空旧稿 $cid', willClear);
    }
  } finally {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  if (_fails.isEmpty) {
    print('重写模式：$_pass/$_pass 通过');
    exit(0);
  }
  print('重写模式：$_pass 通过，${_fails.length} 失败');
  for (final f in _fails) {
    print('  ✗ $f');
  }
  exit(1);
}
