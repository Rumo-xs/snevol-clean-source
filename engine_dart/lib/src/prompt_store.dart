/// 提示词仓库：**唯一真相源**是 `engine_dart/prompts/zh/*.json`。
///
/// 源码里不放任何提示词副本 —— 两份必然漂移，而且漂了没人发现：
/// 要么改文件不生效、要么改代码覆盖了文件，两种都会让人以为是"模型不给力"。
///
/// 所以这里**没有内置兜底**：文件缺了就抛 [PromptMissing]，把问题暴露在第一次调用上，
/// 而不是拿一份过期的旧文本继续跑。
///
/// 代价是发布时 `prompts/` 必须跟着走。查找顺序：
/// `SNEVOL_PROMPTS_DIR` → exe 同级 `prompts/zh` → 包根 `prompts/zh`。
///
/// 其余两条：热重载按文件 mtime + size，最多每 500ms 扫一次目录；
/// 变量用 `{{name}}` 占位，由调用方 [fill]。
///
/// slot 命名：`sys.*` 系统提示 / `usr.*` 用户回合 / `frag.*` 片段。
library;

import 'dart:convert';
import 'dart:io';

import 'paths.dart';
import 'textio.dart';

/// 提示词缺失。带着 key 和目录一起抛 —— 只说"缺提示词"没法让人去修。
class PromptMissing implements Exception {
  PromptMissing(this.key, this.dir);

  final String key;
  final String dir;

  @override
  String toString() =>
      '缺少提示词「$key」。检查 $dir 下的 json，或设置环境变量 SNEVOL_PROMPTS_DIR。';
}

class PromptStore {
  PromptStore({String? dir, bool watch = true})
      : dir = dir ?? Paths.dartPromptsDir,
        _watch = watch;

  final String dir;
  final bool _watch;

  static PromptStore? _default;

  /// 进程内共享一份。提示词是全局资源，多份缓存只会互相打架。
  static PromptStore get instance => _default ??= PromptStore();

  /// 测试/换目录用。
  static void useDir(String dir) => _default = PromptStore(dir: dir);

  /// 两次扫盘的最小间隔。热重载延迟上限就是这个数。
  static const int _scanGapMs = 500;

  /// 引擎跑起来必须有的 slot。启动自检用 —— 缺一个就说不清楚话。
  static const List<String> required = [
    'sys.agent',
    'sys.task.write',
    'sys.task.default',
    'usr.auto.premise',
    'usr.auto.cast',
    'usr.auto.outline',
    'usr.auto.chapter',
    'usr.absorb.chapter',
    'usr.check.prefs',
    'frag.style.anchor',
    // 写作工艺层（分段正文 + 二次润色）。缺了 `craft.json` 时正文会退回老的一次调用，
    // 但那种降级必须是**看得见**的 —— 让它在这里就报出来，而不是等出稿变差才发现。
    'sys.craft.draft',
    'usr.craft.beat',
    'sys.craft.polish',
    'usr.craft.polish',
    // 审稿标准。缺了它 agent 的「写完自查」就成了空话 —— 工具会报错，
    // 而不是假装审过。
    'sys.craft.critic',
    'usr.craft.critic',
  ];

  final Map<String, String> _slots = {};
  final Map<String, String> _stamps = {};
  int _lastScan = 0;

  /// 取一个 slot。**缺失直接抛**，不回落到任何内置副本。
  String get(String key) {
    _refresh();
    final v = _slots[key];
    if (v != null && v.trim().isNotEmpty) return v;
    throw PromptMissing(key, dir);
  }

  /// 取出来再把 `{{name}}` 换成实际值。没传的占位原样保留（便于发现漏填）。
  String fill(String key, Map<String, String> vars) {
    var t = get(key);
    for (final e in vars.entries) {
      t = t.replaceAll('{{${e.key}}}', e.value);
    }
    return t;
  }

  /// 启动自检：缺哪些，一次说清。
  List<String> missing() {
    _refresh();
    return [
      for (final k in required)
        if ((_slots[k] ?? '').trim().isEmpty) k
    ];
  }

  /// 强制下次调用重新扫盘（测试用）。
  void invalidate() {
    _lastScan = 0;
    _stamps.clear();
  }

  /// 当前生效的 slot 名，排错用。
  List<String> get loadedKeys => _slots.keys.toList()..sort();

  /// 全部 slot 的快照（给设置页的编辑器用）。
  Map<String, String> snapshot() {
    _refresh();
    return Map<String, String>.from(_slots);
  }

  /// 改一个 slot 并**写回它所在的 json 文件**。
  ///
  /// 写完立刻 `invalidate()`，下一次 `get` 就会重新扫盘 —— 界面上点保存，
  /// 500ms 内下一次对话就用上新提示词，不用重启引擎。
  /// 缩进保留两格：这些文件是给人看的，压成一行等于毁掉它的可读性。
  void save(String key, String text) {
    final d = Directory(dir);
    if (!d.existsSync()) throw StateError('提示词目录不存在：$dir');
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      Object? raw;
      try {
        raw = jsonDecode(readText(f));
      } catch (_) {
        continue; // 坏文件跳过，不因为一个坏的挡住保存
      }
      if (raw is! Map) continue;
      final slots = raw['slots'];
      if (slots is! Map || !slots.containsKey(key)) continue;
      slots[key] = text;
      f.writeAsStringSync(
          '${const JsonEncoder.withIndent('  ').convert(raw)}\n');
      invalidate();
      return;
    }
    throw StateError('没有哪个提示词文件里定义 $key');
  }

  void _refresh() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_watch && now - _lastScan < _scanGapMs) return;
    _lastScan = now;

    final d = Directory(dir);
    if (!d.existsSync()) {
      _slots.clear();
      return;
    }

    final files = d
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    if (files.isEmpty) {
      _slots.clear();
      return;
    }

    final stamps = <String, String>{};
    var changed = false;
    for (final f in files) {
      final stamp =
          '${f.lastModifiedSync().millisecondsSinceEpoch}:${f.lengthSync()}';
      stamps[f.path] = stamp;
      if (_stamps[f.path] != stamp) changed = true;
    }
    if (!changed && _stamps.length == stamps.length) return;

    _stamps
      ..clear()
      ..addAll(stamps);
    _slots.clear();
    for (final f in files) {
      try {
        final j = jsonDecode(readText(f));
        if (j is! Map) continue;
        final slots = j['slots'];
        if (slots is! Map) continue;
        slots.forEach((k, v) {
          if (v is String && v.trim().isNotEmpty) _slots['$k'] = v;
        });
      } catch (_) {
        // 一个文件坏了不影响别的；它负责的 slot 会以「缺失」的形式暴露出来
        continue;
      }
    }
  }
}
