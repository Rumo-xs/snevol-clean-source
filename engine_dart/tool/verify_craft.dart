// 分段计划的纯函数验证。跑法：dart run tool/verify_craft.dart
//
// 只验算数和切片，不碰模型 —— 这部分错一次，整章的字数刻度就全乱了。
import 'package:snevol_engine/src/write_craft.dart';

void main() {
  var bad = 0;
  void check(String name, bool ok, [String extra = '']) {
    print('${ok ? "ok  " : "FAIL"} $name${extra.isEmpty ? "" : "  ($extra)"}');
    if (!ok) bad++;
  }

  // 1. 8000 字 → 4 段，每段 2000
  var b = planBeats(8000);
  check('8000 分 4 段', b.length == 4, '${b.map((x) => x.target).toList()}');
  check('8000 总和守恒', b.fold<int>(0, (n, x) => n + x.target) == 8000);

  // 2. 短章不切：1500 字一段写完
  b = planBeats(1500);
  check('1500 不切段', b.length == 1, '${b.length}');

  // 3. 3000 字 → 2 段
  b = planBeats(3000);
  check('3000 分 2 段', b.length == 2, '${b.map((x) => x.target).toList()}');
  check('3000 总和守恒', b.fold<int>(0, (n, x) => n + x.target) == 3000);

  // 4. 极端：0 / 负数 不该炸
  check('0 字兜底 1 段', planBeats(0).length == 1);
  check('负数兜底 1 段', planBeats(-100).length == 1);

  // 5. 每段不得低于 minSeg —— 4000 字切成 2 段各 2000 才对，不能切成更多
  b = planBeats(4000);
  check('4000 分 2 段', b.length == 2, '${b.map((x) => x.target).toList()}');

  // 6. 剧情点均分：不丢、不重、顺序不乱
  final pts = ['开场', '冲突', '反转', '收束'];
  b = planBeats(8000, points: pts);
  final flat = [for (final x in b) ...x.points];
  check('剧情点不丢', flat.length == pts.length, '$flat');
  check('剧情点不重', flat.toSet().length == flat.length);
  check('剧情点顺序保持', flat.join(',') == pts.join(','));

  // 7. 点比段少：允许后面几段是空的，但不能崩
  b = planBeats(8000, points: ['只有一件事']);
  check('点少于段不崩', b.length == 4 && b.first.points.length == 1);

  // 8. 段号与首尾标记
  b = planBeats(6000);
  check('段号 1..n', b.map((x) => x.index).join(',') ==
      List.generate(b.length, (i) => i + 1).join(','));
  check('首段标记', b.first.isFirst && !b.first.isLast);
  check('末段标记', b.last.isLast && !b.last.isFirst);

  // 9. brief 里认字数（agent 路径靠它决定要不要分段）
  check('认「6000 字」', charsFromBrief('写这一章，6000 字') == 6000,
      '${charsFromBrief('写这一章，6000 字')}');
  check('认「8千字」', charsFromBrief('大概 8千字 就行') == 8000,
      '${charsFromBrief('大概 8千字 就行')}');
  check('认「1.5 万字」', charsFromBrief('写 1.5 万字') == 15000,
      '${charsFromBrief('写 1.5 万字')}');
  check('认区间取最大', charsFromBrief('2000-3000字之间') == 3000,
      '${charsFromBrief('2000-3000字之间')}');
  check('不猜「写长一点」', charsFromBrief('写长一点，细节多一点') == 3200,
      '${charsFromBrief('写长一点，细节多一点')}');
  check('空串走兜底', charsFromBrief('') == 3200);
  check('兜底可覆盖', charsFromBrief('随便', fallback: 5000) == 5000);

  print(bad == 0 ? '\n全部通过' : '\n$bad 项失败');
}
