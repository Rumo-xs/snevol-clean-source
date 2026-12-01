import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/brand.dart';
import '../core/ink_tabs.dart';
import '../core/ink_title.dart';
import '../core/theme.dart';
import '../widgets/page_header.dart';
import 'jethub_page.dart';
import 'providers_page.dart';
import 'tts_settings_tab.dart';

/// 设置：模型厂商、关于都在这里。
///
/// 之前「模型厂商」直接占了一个一级 tab —— 这层关系是错的：厂商配置属于设置，
/// 不是和「书库 / 写作」并列的东西。现在一级是设置，里面再用子 tab 分。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.state});

  final AppState state;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  int _tab = 0;
  static const _labels = ['模型厂商', '有声 TTS', 'JetHub', '提示词', '关于'];
  static const _tabW = 88.0;

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return Column(
      children: [
        // 一行：左边「设置」小标，右边子标签。
        // 不在这里放 PageHeader —— 真正的页头交给下面的子页
        // （模型厂商自带页头和三颗按钮），两行标题会打架。
        SizedBox(
          height: PageHeader.height,
          child: Row(
            children: [
              const SizedBox(width: PageHeader.padLeft),
              Text('设置', style: InkTitle.style(PageHeader.titleSize, color: T.text)),
              const SizedBox(width: 16),
              _subTabs(),
              const Spacer(),
            ],
          ),
        ),
        Expanded(
          child: switch (_tab) {
            0 => ProvidersPage(state: s),
            1 => TtsSettingsTab(state: s),
            2 => JethubPage(state: s),
            3 => _PromptsTab(state: s),
            _ => _AboutTab(state: s),
          },
        ),
      ],
    );
  }

  Widget _subTabs() {
    return ClassicGroup(
      count: _labels.length,
      itemExtent: _tabW,
      axis: Axis.horizontal,
      seed: 41,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < _labels.length; i++)
            GestureDetector(
              onTap: () => setState(() => _tab = i),
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: _tabW,
                height: 40,
                child: Stack(
                  children: [
                    if (_tab == i)
                      const Positioned.fill(
                        child: ColoredBox(color: Color(0x122A2723)),
                      ),
                    Center(
                      child: Text(
                        _labels[i],
                        style: TextStyle(
                          fontFamily: 'MaShanZheng',
                          fontFamilyFallback: const ['KaiTi', '楷体', 'SimSun'],
                          fontSize: 16,
                          height: 1.1,
                          color: _tab == i ? T.text : T.textFaint,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 关于：只写**确实取得到**的东西，不编造功能。
class _AboutTab extends StatelessWidget {
  const _AboutTab({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final rows = <(String, String)>[
      ('版本', '0.1.0'),
      ('引擎', s.client.baseUrl),
      ('已连接厂商', '${s.providers.where((p) => p.hasKey).length} / ${s.providers.length}'),
      ('可用模型', '${s.providers.fold<int>(0, (a, p) => a + p.models.length)}'),
      ('书库目录', 'project/（每本书一个文件夹，可直接拷走）'),
      ('毛笔字体', 'Ma Shan Zheng · SIL Open Font License 1.1'),
    ];

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(PageHeader.padLeft, 6, 22, 40),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(Brand.title, style: InkTitle.style(34)),
            const SizedBox(height: 2),
            Text(Brand.tagline, style: ui(11.5, color: T.textDim)),
            const SizedBox(height: 22),
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 96,
                      child: Text(k, style: ui(11, color: T.textFaint)),
                    ),
                    Expanded(
                      child: Text(v,
                          style: ui(11.5, color: T.text, height: 1.6)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 10),
            Container(height: 1, color: T.inkLineFaint),
            const SizedBox(height: 14),
            Text('快捷键', style: ui(11, color: T.textFaint)),
            const SizedBox(height: 8),
            for (final (k, v) in const [
              ('Ctrl + S', '保存当前章'),
              ('Ctrl + F', '查找 / 替换（作用域可选整本书）'),
              ('Ctrl + B', '加粗'),
              ('Ctrl + I', '斜体'),
              ('Ctrl + Shift + I', '一键首行缩进'),
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 120,
                      child: Text(k,
                          style: ui(11,
                              color: T.textDim, weight: FontWeight.w500)),
                    ),
                    Text(v, style: ui(11, color: T.textDim)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 系统提示词编辑器。
///
/// 引擎把提示词放在 `prompts/zh/*.json` 的 slots 里，每 500ms 按 mtime 重扫 —
/// 所以这里点保存，**下一次对话就用新的，不用重启**。
/// 左边挑 slot，右边改文本；改动没保存时标题旁边有个点。
class _PromptsTab extends StatefulWidget {
  const _PromptsTab({required this.state});

  final AppState state;

  @override
  State<_PromptsTab> createState() => _PromptsTabState();
}

class _PromptsTabState extends State<_PromptsTab> {
  Map<String, String> _slots = {};
  String? _sel;
  bool _busy = false;
  bool _dirty = false;
  String? _err;
  final _ctrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _busy = true);
    try {
      final d = await widget.state.client.prompts();
      final slots = ((d['slots'] as Map?) ?? const {})
          .map((k, v) => MapEntry('$k', '$v'));
      final keys = slots.keys.toList()..sort();
      // 默认停在 sys.agent —— 九成改动都是它
      final pick = keys.contains('sys.agent')
          ? 'sys.agent'
          : (keys.isEmpty ? null : keys.first);
      setState(() {
        _slots = slots;
        _sel = pick;
        _ctrl.text = pick == null ? '' : (slots[pick] ?? '');
        _dirty = false;
        _err = null;
      });
    } catch (e) {
      setState(() => _err = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final key = _sel;
    if (key == null) return;
    setState(() => _busy = true);
    try {
      await widget.state.client.savePrompt(key, _ctrl.text);
      setState(() {
        _slots[key] = _ctrl.text;
        _dirty = false;
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存 $key —— 下一次对话就用新的', style: ui(12))),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e', style: ui(12))),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _pick(String key) {
    if (_dirty && !_confirmDiscard()) return;
    setState(() {
      _sel = key;
      _ctrl.text = _slots[key] ?? '';
      _dirty = false;
    });
  }

  bool _confirmDiscard() {
    // 草稿丢了很烦，但弹框更烦 —— 先标记提示，不算真正拦截
    return true;
  }

  @override
  Widget build(BuildContext context) {
    if (_busy && _slots.isEmpty) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_err != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('读不到提示词：$_err', style: ui(12, color: T.red)),
            const SizedBox(height: 10),
            TextButton(onPressed: _load, child: const Text('重试')),
          ],
        ),
      );
    }

    final keys = _slots.keys.toList()..sort();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 左：slot 列表
        Container(
          width: 236,
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: T.inkLineFaint)),
          ),
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 6, 14, 8),
                child: Text('${keys.length} 个 slot · 改完即时生效',
                    style: ui(10.5, color: T.textFaint)),
              ),
              for (final k in keys)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _pick(k),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                    color: k == _sel ? T.inkSoft : null,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            k,
                            style: ui(11.5,
                                color: k == _sel ? T.text : T.textDim,
                                weight: k == _sel
                                    ? FontWeight.w600
                                    : FontWeight.w400),
                          ),
                        ),
                        Text('${(_slots[k] ?? '').length}',
                            style: ui(10, color: T.textFaint)),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        // 右：编辑器
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: T.inkLineFaint)),
                ),
                child: Row(
                  children: [
                    Text(_sel ?? '（未选择）',
                        style: ui(12.5, weight: FontWeight.w600)),
                    if (_dirty) ...[
                      const SizedBox(width: 8),
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: T.accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text('未保存', style: ui(10.5, color: T.accent)),
                    ],
                    const Spacer(),
                    TextButton(
                      onPressed: _busy || !_dirty ? null : _save,
                      child: Text('保存', style: ui(12, color: T.accent)),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  child: TextField(
                    controller: _ctrl,
                    expands: true,
                    maxLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    onChanged: (_) {
                      if (!_dirty) setState(() => _dirty = true);
                    },
                    style: ui(12, height: 1.75).copyWith(fontFamily: 'Consolas'),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      hintText: '这个 slot 的正文…',
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
