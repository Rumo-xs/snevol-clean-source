import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/ink_icons.dart';

/// 蓝图页的三种草稿。用可变副本编辑，点保存才提交，避免每敲一个字就发请求。
class CharDraft {
  CharDraft({
    this.id = '',
    String name = '',
    this.role = '配角',
    String desc = '',
    String voice = '',
    String gender = '',
    String age = '',
    String identity = '',
    String personality = '',
    String appearance = '',
    String skills = '',
    String speech = '',
    String background = '',
    String aliases = '',
    String status = '',
    this.firstChapter = '',
  })  : name = TextEditingController(text: name),
        desc = TextEditingController(text: desc),
        voice = TextEditingController(text: voice),
        gender = TextEditingController(text: gender),
        age = TextEditingController(text: age),
        identity = TextEditingController(text: identity),
        personality = TextEditingController(text: personality),
        appearance = TextEditingController(text: appearance),
        skills = TextEditingController(text: skills),
        speech = TextEditingController(text: speech),
        background = TextEditingController(text: background),
        aliases = TextEditingController(text: aliases),
        status = TextEditingController(text: status);

  String id;
  String role;
  String firstChapter;
  final TextEditingController name;
  final TextEditingController desc;
  final TextEditingController voice;
  final TextEditingController gender;
  final TextEditingController age;
  final TextEditingController identity;
  final TextEditingController personality;
  final TextEditingController appearance;
  final TextEditingController skills;
  final TextEditingController speech;
  final TextEditingController background;
  final TextEditingController aliases;
  final TextEditingController status;

  void dispose() {
    for (final c in [name, desc, voice, gender, age, identity, personality,
                     appearance, skills, speech, background, aliases, status]) {
      c.dispose();
    }
  }

  Map<String, dynamic> toJson(int index) => {
        'id': id.isEmpty ? 'c${index + 1}' : id,
        'name': name.text.trim(),
        'role': role,
        'desc': desc.text.trim(),
        'voice': voice.text.trim(),
        'gender': gender.text.trim(),
        'age': age.text.trim(),
        'identity': identity.text.trim(),
        'personality': personality.text.trim(),
        'appearance': appearance.text.trim(),
        'skills': skills.text.trim(),
        'speech': speech.text.trim(),
        'background': background.text.trim(),
        'status': status.text.trim(),
        'aliases': aliases.text
            .split(RegExp(r'[，,、\s]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
      };
}

class VolumeDraft {
  VolumeDraft({required this.index, String title = '', String summary = ''})
      : title = TextEditingController(text: title),
        summary = TextEditingController(text: summary);

  final int index;
  final TextEditingController title;
  final TextEditingController summary;

  void dispose() {
    title.dispose();
    summary.dispose();
  }

  Map<String, dynamic> toJson() => {
        'index': index,
        'title': title.text.trim(),
        'summary': summary.text.trim(),
      };
}

class DebtDraft {
  DebtDraft({
    this.id = '',
    String name = '',
    this.planted = '',
    this.due = '',
    this.resolved = '',
  }) : name = TextEditingController(text: name);

  String id;
  String planted;
  String due;
  String resolved;
  final TextEditingController name;

  bool get open => resolved.isEmpty;

  void dispose() => name.dispose();

  Map<String, dynamic> toJson(int index) => {
        'id': id.isEmpty ? 'd${(index + 1).toString().padLeft(3, '0')}' : id,
        'name': name.text.trim(),
        'planted': planted,
        'due': due,
        'resolved': resolved,
      };
}

class CharacterTab extends StatelessWidget {
  const CharacterTab({
    super.key,
    required this.items,
    required this.onAdd,
    required this.onRemove,
  });

  final List<CharDraft> items;
  final VoidCallback onAdd;
  final void Function(int index) onRemove;

  static const _roles = ['主角', '配角', '反派', '龙套'];

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _bar('角色卡 · ${items.length}', '上下文按本章在场角色加载，没填就只加载主角', onAdd, '添加角色'),
        Expanded(
          child: items.isEmpty
              ? _empty('还没有角色')
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 30),
                  itemCount: items.length,
                  itemBuilder: (_, i) => _card(i),
                ),
        ),
      ],
    );
  }

  Widget _card(int i) {
    final c = items[i];
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 12),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(T.radius),
        border: Border.all(color: T.inkLine),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 110,
                child: _tf(c.name, '名字', 12.5),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: T.surfaceAlt,
                  borderRadius: BorderRadius.circular(T.radiusSm),
                  border: Border.all(color: T.inkLine),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _roles.contains(c.role) ? c.role : '配角',
                    isDense: true,
                    dropdownColor: T.surfaceAlt,
                    icon: const BrushIcon(Icons.expand_more, size: 14, color: T.textFaint),
                    style: ui(11.5),
                    items: [
                      for (final r in _roles)
                        DropdownMenuItem(value: r, child: Text(r, style: ui(11.5))),
                    ],
                    onChanged: (v) => c.role = v ?? '配角',
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(child: _tf(c.aliases, '别名（逗号分隔）', 11)),
              InkWell(
                onTap: () => onRemove(i),
                borderRadius: BorderRadius.circular(4),
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: BrushIcon(Icons.close, size: 14, color: T.textFaint),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(children: [
            SizedBox(width: 56, child: _tf(c.gender, '性别', 11)),
            const SizedBox(width: 6),
            SizedBox(width: 70, child: _tf(c.age, '年龄', 11)),
            const SizedBox(width: 6),
            Expanded(child: _tf(c.identity, '身份 / 职业', 11)),
          ]),
          const SizedBox(height: 6),
          _tf(c.personality, '性格：三个词 + 一条行为倾向', 11.5),
          const SizedBox(height: 6),
          _tf(c.speech, '说话方式：口癖、句长、怎么称呼人', 11.5),
          const SizedBox(height: 6),
          _tf(c.appearance, '外貌：身高体型、发型、特征、惯常穿着', 11.5),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(child: _tf(c.skills, '能力 / 短板', 11.5)),
            const SizedBox(width: 6),
            Expanded(child: _tf(c.voice, '声线锚点（配音用）', 11.5)),
          ]),
          const SizedBox(height: 6),
          _tf(c.background, '背景：家庭、经历、与主线的关系', 11.5),
          const SizedBox(height: 6),
          _tf(c.status, '当前状态（每章写完自动回填，可手改）', 11.5),
          if (c.firstChapter.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('首次登场 ${c.firstChapter}',
                  style: ui(9.5, color: T.textFaint)),
            ),
        ],
      ),
    );
  }

  Widget _tf(TextEditingController ctl, String hint, double size) => TextField(
        controller: ctl,
        style: ui(size),
        decoration: InputDecoration(
          hintText: hint,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        ),
      );
}

class VolumeTab extends StatelessWidget {
  const VolumeTab({super.key, required this.items, required this.onAdd});

  final List<VolumeDraft> items;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _bar('卷 · ${items.length}', '卷摘要是长篇的分层关键：写完一卷压一次', onAdd, '添加卷'),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 30),
            itemCount: items.length,
            itemBuilder: (_, i) {
              final v = items[i];
              return Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                decoration: BoxDecoration(
                  color: T.surface,
                  borderRadius: BorderRadius.circular(T.radius),
                  border: Border.all(color: T.inkLine),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('第 ${v.index} 卷',
                            style: ui(11, color: T.accent, weight: FontWeight.w600)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: v.title,
                            style: ui(12.5),
                            decoration: const InputDecoration(
                              hintText: '卷名',
                              isDense: true,
                              contentPadding:
                                  EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: v.summary,
                      maxLines: 3,
                      style: ui(12, height: 1.6),
                      decoration: const InputDecoration(
                        hintText: '150 字内',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class DebtTab extends StatelessWidget {
  const DebtTab({
    super.key,
    required this.items,
    required this.chapterIds,
    required this.onAdd,
    required this.onRemove,
    required this.onChanged,
  });

  final List<DebtDraft> items;
  final List<String> chapterIds;
  final VoidCallback onAdd;
  final void Function(int index) onRemove;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final open = items.where((d) => d.open).length;
    return Column(
      children: [
        _bar('伏笔 · 未回收 $open / ${items.length}',
            '超期未收会在上下文里标【超期】，提醒模型别忘', onAdd, '记一笔'),
        Expanded(
          child: items.isEmpty
              ? _empty('还没有伏笔')
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 30),
                  itemCount: items.length,
                  itemBuilder: (_, i) => _row(i),
                ),
        ),
      ],
    );
  }

  Widget _row(int i) {
    final d = items[i];
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: T.surface,
        borderRadius: BorderRadius.circular(T.radiusSm),
        border: Border.all(color: d.open ? T.border : T.borderStrong),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: d.name,
              style: ui(12, color: d.open ? T.text : T.textFaint),
              decoration: const InputDecoration(
                hintText: '伏笔内容',
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
          const SizedBox(width: 8),
          _chapterPicker('埋于', d.planted, (v) {
            d.planted = v;
            onChanged();
          }),
          const SizedBox(width: 6),
          _chapterPicker('收于', d.due, (v) {
            d.due = v;
            onChanged();
          }),
          const SizedBox(width: 6),
          Tooltip(
            message: d.open ? '标记已回收' : '已回收',
            child: InkWell(
              onTap: () {
                d.resolved = d.open ? (chapterIds.isNotEmpty ? chapterIds.last : 'done') : '';
                onChanged();
              },
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: BrushIcon(
                  d.open ? Icons.radio_button_unchecked : Icons.check_circle,
                  size: 15,
                  color: d.open ? T.textFaint : T.green,
                ),
              ),
            ),
          ),
          InkWell(
            onTap: () => onRemove(i),
            borderRadius: BorderRadius.circular(4),
            child: const Padding(
              padding: EdgeInsets.all(4),
              child: BrushIcon(Icons.close, size: 13, color: T.textFaint),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chapterPicker(String hint, String value, ValueChanged<String> onPick) {
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: T.inkLine),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: chapterIds.contains(value) ? value : null,
          hint: Text(hint, style: ui(9.5, color: T.textFaint)),
          isDense: true,
          dropdownColor: T.surfaceAlt,
          icon: const BrushIcon(Icons.expand_more, size: 12, color: T.textFaint),
          style: ui(10),
          items: [
            for (final c in chapterIds)
              DropdownMenuItem(value: c, child: Text(c, style: ui(10))),
          ],
          onChanged: (v) => onPick(v ?? ''),
        ),
      ),
    );
  }
}

Widget _bar(String title, String hint, VoidCallback onAdd, String action) {
  return Container(
    height: 44,
    padding: const EdgeInsets.symmetric(horizontal: 20),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: T.border)),
    ),
    child: Row(
      children: [
        Text(title, style: ui(12.5, weight: FontWeight.w600, color: T.text)),
        const SizedBox(width: 10),
        Expanded(
          child: Text(hint,
              style: ui(10.5, color: T.textFaint),
              overflow: TextOverflow.ellipsis),
        ),
        TextButton.icon(
          onPressed: onAdd,
          icon: const BrushIcon(Icons.add, size: 14, color: T.accent),
          label: Text(action, style: ui(11.5, color: T.accent)),
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 28),
          ),
        ),
      ],
    ),
  );
}

Widget _empty(String text) {
  return Center(
    child: Padding(
      padding: const EdgeInsets.all(30),
      child: Text(text,
          textAlign: TextAlign.center,
          style: ui(11.5, color: T.textFaint, height: 1.9)),
    ),
  );
}
