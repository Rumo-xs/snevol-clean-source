import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:snevol/mobile/mobile_boot.dart';
import 'package:snevol_engine/snevol_engine.dart';

/// 移动端把资源打进 APK 的三处：厂商声明、示例书、运行态目录。
///
/// 这三处最容易出的错是"资源没在 pubspec 里声明"——`rootBundle.load` 抛异常，
/// 而调用方为了不挡住启动把异常吞了，结果就是**真机上永远没有模型/没有示例书**，
/// 编辑器里还看不出任何异常。所以这里直接把资源读一遍。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('snevol-mobile-');
    Paths.homeOverride = tmp.path;
    Paths.projectsOverride = null;
  });

  tearDown(() {
    Paths.homeOverride = null;
    Paths.projectsOverride = null;
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 偶尔删不掉
    }
  });

  test('启动预置：12 份厂商声明铺到 <home>/providers', () async {
    await MobileBoot.prepare();
    final dir = Directory(joinPath([tmp.path, 'providers']));
    expect(dir.existsSync(), isTrue);
    final names = dir
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .toSet();
    expect(names.length, 12, reason: '厂商声明少了：$names');
    expect(names.contains('deepseek.json'), isTrue);
    expect(names.contains('openai.json'), isTrue);
    // 用户点名要的两条通路必须在：opencode zen/go、jethub 网关
    expect(names.contains('opencode.json'), isTrue,
        reason: '缺 opencode（zen/go）声明');
    expect(names.contains('jethub.json'), isTrue);
  });
}
