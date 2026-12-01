import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 与 runner 的原生能力通信：打开文件对话框、接收拖进来的文件。
///
/// 为一个「选择文件」引入整套 file_picker 插件不划算；对话框和拖放本来
/// 就是系统自带的能力，直接在 runner / MainActivity 里接住即可。
///
/// 两条通道的分工：
/// - `snevol/native`  —— Windows runner 实现的**原始路径**选择器；
/// - `snevol/platform` —— Android 侧的 SAF（content:// 由原生复制成真实路径）。
const _native = MethodChannel('snevol/native');
const _platform = MethodChannel('snevol/platform');

/// 最近一次拖进窗口的文件路径（导入对话框监听它）。
final ValueNotifier<String?> droppedFile = ValueNotifier<String?>(null);

void initNativeBridge() {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
  ServicesBinding.instance.defaultBinaryMessenger
      .setMessageHandler('snevol/drop', (ByteData? data) async {
    if (data == null) return null;
    droppedFile.value = utf8.decode(data.buffer.asUint8List());
    return null;
  });
}

/// 打开系统文件对话框，取消返回 null。
///
/// Android 上走 SAF：选中后原生把 `content://` 复制进 `cacheDir/imports/`
/// 再回传真实路径 —— 引擎读的是文件，不是 URI。
/// 以前这里只打 Windows 的通道，Android 上抛 MissingPluginException 被
/// 下面这个 `catch` 吞成 null，界面上就是"点了没反应"。
Future<String?> pickEbookFile() async {
  final list = await pickFiles();
  return list.isEmpty ? null : list.first;
}

/// 用系统浏览器打开外链（JetHub 登录用）。
///
/// 走原生通道而不是引 `url_launcher`：那个是插件，装上就要跟原生侧版本对齐，
/// 而这个项目一直刻意保持"零第三方依赖"（见 pubspec 注释）。
/// Kotlin 那边本来就有 `openUrl` 的 case，这里只差一层 Dart 封装。
Future<bool> openExternalUrl(String url) async {
  if (url.isEmpty) return false;
  try {
    final ok = await _platform.invokeMethod<bool>('openUrl', {'url': url});
    return ok ?? false;
  } catch (_) {
    // 桌面端没这个 channel / 没有默认浏览器：返回 false，调用方降级成"复制链接"
    return false;
  }
}

/// 一次选多个文件（知识库导入用）。Android 走 SAF 多选；其它平台退化成单选。
Future<List<String>> pickFiles() async {
  if (Platform.isAndroid || Platform.isIOS) {
    try {
      final got = await _platform.invokeMethod<List<Object?>>('pickFiles');
      return [
        for (final p in got ?? const <Object?>[])
          if ('$p'.isNotEmpty) '$p'
      ];
    } catch (_) {
      // 平台不支持多选（或 SAF 不可用）：降级成空列表，调用方转手填路径

      return const [];
    }
  }
  try {
    final one = await _native.invokeMethod<String>('pickFile');
    return (one == null || one.isEmpty) ? const [] : [one];
  } catch (_) {
    // 平台不支持 / 用户取消：空列表，调用方转成手填路径
    return const [];
  }
}

/// 把本地文件存到用户选的位置（Android 走 SAF「保存到」）。
///
/// 引擎导出时写的是 app 私有目录，用户在任何文件管理器里都看不到；
/// 这里让系统弹一次保存框，落到用户自己选的地方。
///
/// 传的是**路径**不是字节：文件就在本机，让原生自己读，省一次序列化。
/// 返回目标位置；用户取消返回 null；平台不支持返回 ''。
Future<String?> saveLocalFile(String name, String srcPath) async {
  if (!(Platform.isAndroid || Platform.isIOS)) return '';
  try {
    return await _platform
        .invokeMethod<String>('saveFile', {'name': name, 'path': srcPath});
  } on PlatformException catch (e) {
    debugPrint('[save] 失败：${e.code} ${e.message}');
    return null;
  } catch (e) {
    debugPrint('[save] 失败：$e');
    return null;
  }
}

/// 打开系统**目录**选择框，取消返回 null。
Future<String?> pickFolder() async {
  try {
    return await _native.invokeMethod<String>('pickFolder');
  } catch (_) {
    // 取消与"不支持"都归 null —— 这里分不出，也不必分
    return null;
  }
}
