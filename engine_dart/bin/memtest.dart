// 记忆链路自检：`dart run bin/memtest.dart`
//
// 验的是「它还记不记得自己做过什么」：
//   决策落账 → 最近几条注入上下文 → 按章/关键词召回 → 工具层能翻回来。
import 'dart:convert';
import 'dart:io';

import 'package:snevol_engine/snevol_engine.dart';

int _pass = 0;
final List<String> _fails = [];

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    _pass++;
  } else {
    _fails.add('$name${detail.isEmpty ? '' : ' → $detail'}');
  }
}

void eq(String name, Object? got, Object? want) =>
    check(name, got == want, 'got=$got want=$want');

void main() async {
  final tmp = Directory.systemTemp.createTempSync('snevol-mem-');
  final root = tmp.path.replaceAll('\\', '/');
  const pid = 'b1';
  Directory('$root/$pid').createSync(recursive: true);

  final log = DecisionLog(root);
  eq('空台账', log.all(pid).length, 0);
  eq('空台账 recent', log.recent(pid).length, 0);
  eq('空台账 matching', log.matching(pid, text: '随便').length, 0);

  final d1 = log.add(
    pid,
    goal: '把第12章伏笔收一下',
    outcome: '收在结尾，用旧账本呼应第5章',
    actions: ['write_chapter ch012'],
    refs: ['ch012', '黑账本'],
  );
  eq('id 从 d001 起', d1.id, 'd001');
  check('line 里带 refs', d1.line.contains('ch012'), d1.line);

  log.add(pid, goal: '查林知夏知道几件事', outcome: '她只知道陈屿住院', refs: ['林知夏']);
  log.add(pid, goal: '调整第三卷节奏', outcome: '把收线提前两章');

  eq('三条都在', log.all(pid).length, 3);
  eq('recent 默认取 3', log.recent(pid).length, 3);
  eq('recent(1) 是最新', log.recent(pid, n: 1).first.id, 'd003');

  eq('按章节命中', log.matching(pid, chapterId: 'ch012').length, 1);
  eq('按关键词命中', log.matching(pid, text: '林知夏').length, 1);
  eq('不命中返回空', log.matching(pid, text: '完全无关的词').length, 0);
  eq('章节命中排在关键词前面',
      log.matching(pid, chapterId: 'ch012', text: '林知夏').first.id, 'd001');

  // 注入：最近几条进上下文
  final book = Project(id: pid);
  final lines = [for (final d in log.recent(pid)) d.line];
  final pack = assemble(book, task: 'write', history: lines);
  check('history 块存在', pack.blocks.any((b) => b.key == 'history'));
  check('history 带内容', pack.userText.contains('黑账本'), pack.userText);
  final bare = assemble(book, task: 'write');
  check('没历史时不生成空块', !bare.blocks.any((b) => b.key == 'history'));

  final many = [for (var i = 0; i < 10; i++) '第$i条：${'很长的结论' * 40}'];
  final capped = assemble(book, task: 'write', history: many);
  final hb = capped.blocks.firstWhere((b) => b.key == 'history');
  check('history 有 400 字预算', hb.text.length <= 400, '${hb.text.length}');

  // 坏行容错：台账是副产品，一行写坏不能导致读不出整本
  File(log.pathOf(pid)).writeAsStringSync('坏行\n', mode: FileMode.append);
  eq('坏行不影响读取', log.all(pid).length, 3);

  // 工具层：模型翻旧账走的就是 recall
  final store = ProjectStoreV2(root);
  final b = store.create('记忆测试');
  final tools = Tools(store);
  tools.decisions.add(b.id, goal: '写第2章', outcome: '写完 3200 字', refs: ['ch002']);
  final hit = tools.execute(b.id, 'recall', {'query': 'ch002'});
  check('recall 按章节命中', hit.contains('写第2章'), hit);
  final miss = tools.execute(b.id, 'recall', {'query': '不存在的词'});
  check('recall 不命中给提示', miss.contains('没找到'), miss);
  eq('recall 空 query 报错', tools.execute(b.id, 'recall', {'query': ''}),
      '错误：需要 query');

  // 会话落盘：ChatStore 现在真的会写（重构时这一步丢过）
  final chat = ChatStore(store);
  eq('还没有会话', chat.load(b.id).length, 0);
  chat.append(b.id, {
    'id': 't1',
    'ts': 1.0,
    'instruction': '写第二章',
    'answer': '写完了，3200 字',
    'steps': [],
  });
  final turns = chat.load(b.id);
  eq('会话落盘一条', turns.length, 1);
  eq('会话字段对得上', turns.first['instruction'], '写第二章');

  // 删一轮：必须**整体重写**。只打标记的话，下次 load 又读回来了
  chat.append(b.id, {
    'id': 't2',
    'ts': 2.0,
    'instruction': '改第三章',
    'answer': '改好了',
    'steps': [],
  });
  eq('两轮都在', chat.load(b.id).length, 2);
  check('删得掉', chat.deleteTurn(b.id, 't1'));
  eq('删完只剩一轮', chat.load(b.id).length, 1);
  eq('删的是对的那轮', '${chat.load(b.id).first['id']}', 't2');
  check('删不存在的返回 false', !chat.deleteTurn(b.id, 't9'));
  check('id 为空不崩也不误删', !chat.deleteTurn(b.id, ''));
  eq('空 id 之后数据没动', chat.load(b.id).length, 1);
  chat.clear(b.id);
  eq('清空后没有会话', chat.load(b.id).length, 0);

  // 老数据没有 id（Python 版迁过来的那种）：补一个确定性的，否则删不掉
  File('$root/${b.id}/chat/turns.jsonl').writeAsStringSync(
      '${jsonEncode({'ts': 1700000000000, 'instruction': '老一轮', 'answer': '老结论'})}\n');
  final legacy = chat.load(b.id);
  eq('老数据读得到', legacy.length, 1);
  eq('老数据补上了 id', '${legacy.first['id']}', 't1700000000000');
  // 毫秒必须归一化成秒：前端按秒乘 1000 解析，不归一会显示成五万年后的乱时间
  check('毫秒 ts 归一化成秒', (legacy.first['ts'] as num) < 1e11,
      '${legacy.first['ts']}');
  eq('归一化后的秒值对', (legacy.first['ts'] as num).round(), 1700000000);
  check('老数据也删得掉', chat.deleteTurn(b.id, '${legacy.first['id']}'));
  eq('删完没了', chat.load(b.id).length, 0);

  // 中文书名走路由：path 里是百分号编码的，路由层不解码就会去找一条不存在的路径。
  // 这个 bug 是真机 e2e 才暴露的 —— 单测直接调函数，全绿。
  final cn = store.create('中文书名');
  check('书的 id 就是中文', cn.id.contains('中文'), cn.id);
  final server = EngineServer(
    token: '',
    store: store,
    registry: Registry(dirs: const [], keyDir: '', env: const <String, String>{}),
  );
  final local = LocalEngine(server);
  await local.call('POST', '/v1/projects/${cn.id}/prefs',
      body: {'text': '不要用感叹号'});
  eq('中文书名也能写偏好', PrefsLedger(root).active(cn.id).length, 1);
  final listed = await local.call('GET', '/v1/projects/${cn.id}/prefs') as Map;
  eq('中文书名也能读偏好', ((listed['active'] as List?) ?? []).length, 1);

  // 路由：DELETE /chat/{id} 之前**压根没实现** —— 界面点「删除这一轮」直接 404，
  // 底部弹一个黑框「删除失败：HTTP 404」。这个用例把它钉住。
  final chatStore = ChatStore(store);
  chatStore.append(cn.id, {'id': 'tA', 'ts': 1.0, 'instruction': '一', 'answer': 'A'});
  chatStore.append(cn.id, {'id': 'tB', 'ts': 2.0, 'instruction': '二', 'answer': 'B'});
  final del = await local.call('DELETE', '/v1/projects/${cn.id}/chat/tA') as Map;
  eq('路由删除回 ok', del['ok'], true);
  eq('磁盘上只剩一轮', chatStore.load(cn.id).length, 1);
  final after = await local.call('GET', '/v1/projects/${cn.id}/chat') as Map;
  eq('GET 也看不到被删的那轮', ((after['turns'] as List?) ?? []).length, 1);

  var c404 = 0;
  try {
    await local.call('DELETE', '/v1/projects/${cn.id}/chat/tZZ');
  } on LocalError catch (e) {
    c404 = e.status;
  }
  eq('删不存在的回 404（不静默成功）', c404, 404);

  final cleared =
      await local.call('DELETE', '/v1/projects/${cn.id}/chat') as Map;
  eq('清空整个会话', cleared['ok'], true);
  eq('清空后磁盘为空', chatStore.load(cn.id).length, 0);

  tmp.deleteSync(recursive: true);

  if (_fails.isEmpty) {
    stdout.writeln('记忆链路 ✓ $_pass 项');
  } else {
    stdout.writeln('失败 ${_fails.length} 项（通过 $_pass）：');
    for (final f in _fails) {
      stdout.writeln('  - $f');
    }
  }
  exit(_fails.isEmpty ? 0 : 1);
}
