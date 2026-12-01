import 'dart:ffi';
import 'dart:io';

import 'brand.dart';

/// Windows 标题栏跟随深色。
///
/// 系统默认给的是浅色 caption，装在深色界面上就是一条亮边——一眼廉价。
/// 用 DWM 的 immersive dark mode 属性改掉，不需要动 runner 的 C++。
class WindowChrome {
  static bool _done = false;

  static void applyDarkTitleBar({int attempt = 0}) {
    if (_done || !Platform.isWindows) return;
    final hwnd = _findOwnWindow();
    if (hwnd == 0) {
      // 首帧时窗口可能还没挂上标题，重试几次
      if (attempt < 12) {
        Future.delayed(const Duration(milliseconds: 150),
            () => applyDarkTitleBar(attempt: attempt + 1));
      }
      return;
    }
    _done = true;
    try {
      // 浅色界面必须关掉沉浸式深色：Win10 上没有 CAPTION_COLOR，
      // 开着这个开关会强制一条深色标题栏，跟纸白正文撞在一起。
      final value = _allocInt(0);
      if (value.address == 0) return;
      final buf = value.cast<Void>();
      _setAttr(hwnd, 20, buf, 4); // DWMWA_USE_IMMERSIVE_DARK_MODE
      _setAttr(hwnd, 19, buf, 4); // 老版本 Win10 用 19

      // Win11 22H2+：标题栏直接刷成界面的暖墨色，而不是系统深灰。
      // 颜色是 COLORREF（0x00BBGGRR），所以 0x100E0C 要写成 0x0C0E10。
      final caption = _allocInt(0xE6EEF2); // #F2EEE6
      if (caption.address != 0) {
        _setAttr(hwnd, 35, caption.cast<Void>(), 4); // DWMWA_CAPTION_COLOR
        _globalFree(caption.cast<Void>());
      }
      // 窗口最外那圈 1px 边框也刷成纸色（Win11），别留一条系统灰
      final border = _allocInt(0xD3E1E7); // #E7E1D3 的 BGR
      if (border.address != 0) {
        _setAttr(hwnd, 34, border.cast<Void>(), 4); // DWMWA_BORDER_COLOR
        _globalFree(border.cast<Void>());
      }
      final title = _allocInt(0x16191B); // #1B1916 墨色
      if (title.address != 0) {
        _setAttr(hwnd, 36, title.cast<Void>(), 4); // DWMWA_TEXT_COLOR
        _globalFree(title.cast<Void>());
      }
      _globalFree(buf);
      _stampTitle(hwnd);
    } catch (_) {
      // Win32 调用失败：标题栏只是装饰，坏了不影响任何功能

      // 改不了就算了，不能因为标题栏把应用打挂
    }
  }

  static final DynamicLibrary _user32 = DynamicLibrary.open('user32.dll');
  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final DynamicLibrary _dwm = DynamicLibrary.open('dwmapi.dll');

  static final int Function() _getDesktopWindow = _user32
      .lookupFunction<IntPtr Function(), int Function()>('GetDesktopWindow');
  static final int Function(int, int) _getWindow = _user32
      .lookupFunction<IntPtr Function(IntPtr, Uint32), int Function(int, int)>('GetWindow');
  static final int Function(int, Pointer<Uint32>) _getWindowPid =
      _user32.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint32>),
          int Function(int, Pointer<Uint32>)>('GetWindowThreadProcessId');
  static final int Function(int) _isVisible = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsWindowVisible');
  static final int Function(int) _textLen = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('GetWindowTextLengthW');
  static final Pointer<Void> Function(int, int) _globalAlloc = _kernel32
      .lookupFunction<Pointer<Void> Function(Uint32, IntPtr),
          Pointer<Void> Function(int, int)>('GlobalAlloc');
  static final void Function(Pointer<Void>) _globalFree = _kernel32
      .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('GlobalFree');
  static final int Function(int, int, Pointer<Void>, int) _setAttr = _dwm
      .lookupFunction<Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32),
          int Function(int, int, Pointer<Void>, int)>('DwmSetWindowAttribute');

  /// 标题栏带上构建时间：用户能一眼看出自己开的是不是新包。
  /// 单实例模式下，双击 exe 只会把旧窗口提到前台 —— 没有这个标识根本分不清。
  static void _stampTitle(int hwnd) {
    try {
      final sep = Platform.pathSeparator;
      final dir = File(Platform.resolvedExecutable).parent.path;
      final k = File('$dir${sep}data${sep}flutter_assets${sep}kernel_blob.bin');
      final t = k.lastModifiedSync();
      String two(int n) => n.toString().padLeft(2, '0');
      final stamp = '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
      _setTitle(hwnd, '${Brand.title} ｜ $stamp');
    } catch (_) {
      // 构建时间文件读不到（比如首次运行）：标题就不带时间戳
    }
  }

  static void _setTitle(int hwnd, String text) {
    final units = text.codeUnits;
    final ptr = _globalAlloc(0x40, (units.length + 1) * 2).cast<Uint16>();
    if (ptr.address == 0) return;
    for (var i = 0; i < units.length; i++) {
      ptr[i] = units[i];
    }
    ptr[units.length] = 0;
    _setWindowText(hwnd, ptr);
    _globalFree(ptr.cast());
  }

  static final int Function(int, Pointer<Uint16>) _setWindowText = _user32
      .lookupFunction<Int32 Function(IntPtr, Pointer<Uint16>),
          int Function(int, Pointer<Uint16>)>('SetWindowTextW');

  // ---- 自绘标题栏用到的窗口操作 ----

  static int? _hwnd;

  /// 当前窗口句柄（找不到返回 0）。
  static int get windowHandle => _hwnd ??= _findOwnWindow();

  static final int Function() _releaseCapture = _user32
      .lookupFunction<Int32 Function(), int Function()>('ReleaseCapture');
  static final int Function(int, int, int, int) _sendMessage =
      _user32.lookupFunction<IntPtr Function(IntPtr, Uint32, IntPtr, IntPtr),
          int Function(int, int, int, int)>('SendMessageW');
  static final int Function(int, int, int, int) _postMessage =
      _user32.lookupFunction<Int32 Function(IntPtr, Uint32, IntPtr, IntPtr),
          int Function(int, int, int, int)>('PostMessageW');
  static final int Function(int, int) _showWindow = _user32
      .lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('ShowWindow');
  static final int Function(int) _isZoomed = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsZoomed');

  /// 按住标题栏拖动：把控制权交回系统的非客户区拖动循环。
  static void startDrag() {
    if (!Platform.isWindows) return;
    _releaseCapture();
    _sendMessage(windowHandle, 0x00A1 /*WM_NCLBUTTONDOWN*/, 2 /*HTCAPTION*/, 0);
  }

  static void minimizeWindow() {
    if (Platform.isWindows) _showWindow(windowHandle, 6 /*SW_MINIMIZE*/);
  }

  static void toggleMaximize() {
    if (!Platform.isWindows) return;
    final zoomed = _isZoomed(windowHandle) != 0;
    _showWindow(windowHandle, zoomed ? 9 /*SW_RESTORE*/ : 3 /*SW_MAXIMIZE*/);
  }

  static void closeWindow() {
    if (Platform.isWindows) _postMessage(windowHandle, 0x0010 /*WM_CLOSE*/, 0, 0);
  }

  static Pointer<Int32> _allocInt(int v) {
    final p = _globalAlloc(0x40, 4).cast<Int32>();
    if (p.address != 0) p.value = v;
    return p;
  }

  static int _findOwnWindow() {
    final pidPtr = _allocInt(0).cast<Uint32>();
    if (pidPtr.address == 0) return 0;
    try {
      var hwnd = _getWindow(_getDesktopWindow(), 5);
      while (hwnd != 0) {
        if (_isVisible(hwnd) != 0 && _textLen(hwnd) > 0) {
          _getWindowPid(hwnd, pidPtr);
          if (pidPtr.value == pid) return hwnd;
        }
        hwnd = _getWindow(hwnd, 2);
      }
      return 0;
    } finally {
      _globalFree(pidPtr.cast());
    }
  }
}
