// 外置大脑自检：`dart run bin/brain_test.dart`
// 不依赖 package:test，只用临时目录；验的是「写进去 → 分层 → 搜得到 → 读得出原文」。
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

Future<void> main() async {
  final tmp = await Directory.systemTemp.createTemp('snevol-brain-');
  try {
    final store = ProjectStoreV2(tmp.path);
    final book = store.create('外置大脑测试', premise: '一座城，两个人。');
    final pid = book.id;

    // 1. 三种来源：知识库文档 / 显式经验 / 一轮会话归档
    final kid = KnowledgeBase(store).addDoc(pid,
        title: '世界观·雾港',
        text: '# 雾港\n雾港常年下雨，黑账本记着每一笔交易。\n## 货币\n只用银票。');
    BrainStore(store).commit(pid,
        kind: 'lesson',
        title: '打斗不要写招式名',
        content: '写落点和代价，不写招式名；一招一句，写完立刻接人的反应。');
    final n = BrainStore(store).archive(pid,
        turnId: 't1700000000000',
        instruction: '以后每次写打斗都不要写招式名。',
        answer: '记住了。',
        error: '',
        tools: const ['brain_commit']);
    check('会话候选抽取', n == 1, 'n=$n');

    // 2. L0/L1 目录树：既有账本自动长出节点，不额外调模型
    final nodes = BrainStore(store).nodes(pid);
    final leaves = nodes.where((x) => x.children == 0).map((x) => x.uri).toList();
    check('知识库节点', leaves.contains('novel://$pid/resources/$kid'), '$leaves');
    check('经验节点', leaves.contains('novel://$pid/agent/lesson'), '$leaves');
    check('会话节点', leaves.contains('novel://$pid/sessions/archive'), '$leaves');
    check('目录层存在', nodes.any((x) => x.children > 0));
    check('目录层有摘要', nodes.where((x) => x.children > 0).every((x) => x.l0.isNotEmpty));

    // 3. 检索：中文 bigram + 目录轨迹 + 限定 scope
    final hits = BrainStore(store).find(pid, '打斗 招式名');
    check('检索命中经验', hits.isNotEmpty && hits.first.node.uri.contains('/agent/'),
        '${hits.map((h) => h.node.uri)}');
    check('检索有轨迹', hits.isNotEmpty && hits.first.trace.isNotEmpty, '${hits.first.trace}');
    final scoped = BrainStore(store).find(pid, '雾港', scope: 'resources');
    check('scope 生效', scoped.isNotEmpty && scoped.every((h) => h.node.uri.contains('/resources/')));
    final traceFile = File('${tmp.path}/$pid/brain/traces.jsonl');
    check('轨迹落盘', traceFile.existsSync() && traceFile.readAsStringSync().contains('打斗'));

    // 4. L1/L2 分层：L2 回源到原文，不是备忘摘要
    final l0 = BrainStore(store).read(pid, 'novel://$pid/resources/$kid', level: 'L0');
    final l2 = BrainStore(store).read(pid, 'novel://$pid/resources/$kid', level: 'L2');
    check('L0 短', l0.length <= 130, '${l0.length}');
    check('L2 是原文', l2.contains('只用银票'), l2.substring(0, l2.length.clamp(0, 40)));

    // 5. 上下文装配：只占小预算，不把原文灌进来
    final pack = assemble(book, brain: ['novel://x｜摘要' * 200]);
    final block = pack.blocks.where((b) => b.key == 'brain').toList();
    check('有 brain 块', block.length == 1);
    check('brain 块裁剪到 600 字', block.isNotEmpty && block.first.text.length <= 600,
        '${block.first.text.length}');

    // 6. 工具面：4 个工具可执行
    final tools = Tools(store);
    check('工具名注册', ['brain_tree', 'brain_find', 'brain_read', 'brain_commit']
        .every((n) => tools.allToolNames.contains(n)));
    check('导演面可见', tools.directorToolNames.containsAll(['brain_find', 'brain_commit']));
    final tree = await tools.execute(pid, 'brain_tree', const {});
    check('brain_tree 可执行', tree.contains('agent/'), tree.substring(0, 60));
  } finally {
    tmp.deleteSync(recursive: true);
  }

  if (_fails.isEmpty) {
    stdout.writeln('外置大脑自检通过：$_pass 项');
  } else {
    stderr.writeln('外置大脑自检失败 ${_fails.length} 项：');
    for (final f in _fails) {
      stderr.writeln('  - $f');
    }
    exitCode = 1;
  }
}
