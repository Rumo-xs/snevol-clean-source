// 路由判据的纯逻辑校验：一句话该走哪条路。
//
// 这里不需要网关、不碰磁盘 —— 判错的代价太大（把「第三章那个配角叫什么」
// 当成改写，就会往正文里写东西），所以每条都要有明确期望。
//
// 跑法：dart run tool/_router_check.dart
import '../lib/src/models.dart';
import '../lib/src/write_router.dart';

Project _book(int chapters) {
  final b = Project(id: 'p1', title: 't');
  for (var i = 1; i <= chapters; i++) {
    b.chapters.add(Chapter(
      id: 'ch${i.toString().padLeft(3, '0')}',
      title: '第$i章',
      volume: 1,
    ));
  }
  return b;
}

void main() {
  final book = _book(12);
  final cases = <(String, String, String, String)>[
    // 指令, 当前章, 期望 kind, 期望说明
    ('都说了第二章开头是以陆春媛和奸夫在家开始', '', 'edit', 'where=head'),
    ('第二章开头改成以雨夜开始', '', 'edit', 'where=head'),
    ('把第三章的结尾润色一下', '', 'edit', 'where=tail'),
    ('第四章重写一遍，太啰嗦了', '', 'edit', 'where=all'),
    ('仿写一章 8000 字', '', 'write', ''),
    ('接着写下一章', '', 'write', ''),
    ('继续往下写两千字', '', 'write', ''),
    ('第二章 8000 字', '', 'write', ''),
    ('第三章那个配角叫什么名字？', '', 'chat', '问句'),
    ('为什么第二章要这样写', '', 'chat', '问句'),
    ('帮我看看第三章有没有断层', '', 'chat', '无写动词'),
    ('把这段润色一下', 'ch002', 'edit', '有当前章'),
    ('润色', 'ch002', 'edit', '有当前章'),
    ('排一下第三卷大纲', '', 'chat', '无写动词'),
  ];

  var pass = 0, fail = 0;
  for (final (text, cid, wantKind, wantNote) in cases) {
    final it = classifyWrite(book: book, instruction: text, chapterId: cid);
    var ok = it.kind == wantKind;
    if (ok && wantNote.startsWith('where=')) {
      ok = it.where == wantNote.substring(6);
    }
    if (ok) {
      pass++;
    } else {
      fail++;
    }
    final mark = ok ? '✓' : '✗';
    print('$mark ${it.kind.padRight(5)} ${it.chapters.join(",").padRight(6)} '
        'w=${it.where.padRight(4)} | $text'
        '${ok ? '' : '   ← 期望 $wantKind ${wantNote.isNotEmpty ? wantNote : ''}'}');
  }

  // 字数解析抽检
  print('');
  for (final s in ['8000字', '八千字', '一万二千字', '写 3,000 字', '没提字数']) {
    final it = classifyWrite(book: book, instruction: '接着写。$s', chapterId: 'ch003');
    print('  字数 "$s" → ${it.targetChars}');
  }

  print('\n$pass 通过 / $fail 失败');
}
