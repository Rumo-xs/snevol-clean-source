import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/core/jethub_client.dart';

/// 积分显示的「新鲜度」判据。
///
/// 这几条规则决定了「打开页面要不要自动补一次」——
/// 判错的两种后果都很明显：太激进就每次开页都打上游（慢），
/// 太保守就永远显示旧数字（用户以为积分没变）。
void main() {
  Map<String, dynamic> json({Object? credits, Object? age, String source = ''}) => {
        'id': 'buddy-1',
        'nickname': '空',
        'enabled': true,
        'expires_at': 0,
        'credits': credits,
        'available': credits,
        'package_count': 2,
        'credits_source': source,
        'credits_age': ?age,
      };

  test('没查过：needsRefresh 为真，界面画「—」', () {
    final a = JethubAccount.fromJson(json());
    expect(a.creditsKnown, isFalse);
    expect(a.needsRefresh(), isTrue);
    expect(a.ageLabel, isNull);
    expect(JethubAccount.fmt(a.credits), '—');
  });

  test('刚查回来的实时值：不要再查一遍', () {
    final a = JethubAccount.fromJson(json(credits: 1200, source: 'live'));
    expect(a.creditsKnown, isTrue);
    expect(a.fromSnapshot, isFalse);
    expect(a.needsRefresh(), isFalse);
    expect(a.ageLabel, isNull);
  });

  test('快照 30 秒：60 秒内算新鲜，不刷', () {
    final a = JethubAccount.fromJson(json(credits: 900, age: 30, source: 'snapshot'));
    expect(a.needsRefresh(), isFalse);
    expect(a.ageLabel, '30 秒前');
  });

  test('快照 2 分钟：要静默补一次', () {
    final a = JethubAccount.fromJson(json(credits: 900, age: 125, source: 'snapshot'));
    expect(a.needsRefresh(), isTrue);
    expect(a.ageLabel, '2 分钟前');
  });

  test('快照 3 小时 / 2 天：文案分档', () {
    expect(
      JethubAccount.fromJson(json(credits: 1, age: 3 * 3600, source: 'snapshot')).ageLabel,
      '3 小时前',
    );
    expect(
      JethubAccount.fromJson(json(credits: 1, age: 2 * 86400, source: 'snapshot')).ageLabel,
      '2 天前',
    );
  });

  test('小数积分不取整（上游有 3052.22）', () {
    final a = JethubAccount.fromJson(json(credits: 3052.22, source: 'live'));
    expect(JethubAccount.fmt(a.credits), '3052.2');
    expect(JethubAccount.fmt(1200.0), '1200');
  });

  test('渠道的 login_supported 缺省按支持处理', () {
    final withField = JethubChannel.fromJson({'id': 'opencode', 'login_supported': false});
    expect(withField.loginSupported, isFalse);
    // 老引擎不带这个字段：不能因为升级顺序错位就把按钮全禁了
    final old = JethubChannel.fromJson({'id': 'buddy'});
    expect(old.loginSupported, isTrue);
  });
}
