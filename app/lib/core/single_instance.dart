import 'agent_debug.dart';
import 'dart:ffi';
import 'dart:io';

import 'engine_launcher.dart';

/// 单实例守卫。
///
/// 两个窗口 = 两个引擎 = 两个进程同时写同一个 project/ 目录，跨进程没有互斥，
/// 会静默丢改动。所以第二个实例不许启动：把已经开着的窗口提到前台，然后自己退出。
///
/// 不引第三方包：锁文件用 dart:io 的独占文件锁，提窗用 user32 的几个老 API。
class SingleInstance {
  // 这个句柄必须一直活着：它一被回收，文件锁就释放了，单实例就失效。
  // ignore: unused_field
  static RandomAccessFile? _lock;
  static int? _lockPid;

  /// 抢锁。返回 false 表示已经有一个实例在跑。
  static bool acquire() {
    final dir = _stateDir();
    final lockFile = File('$dir${Platform.pathSeparator}app.lock');
    try {
      lockFile.parent.createSync(recursive: true);
      final raf = lockFile.openSync(mode: FileMode.append);
      // 独占锁：第二个进程在这里抛 FileSystemException
      raf.lockSync(FileLock.exclusive);
      _lock = raf;
      _lockPid = pid;
      // pid 单独一个文件 —— 锁文件上读字节会被 LockFileEx 挡住
      File('$dir${Platform.pathSeparator}app.pid').writeAsStringSync('$pid');
      return true;
    } on FileSystemException {
      return false;
    } catch (e) {
      // 写不了 pid 文件 → 单实例保护形同虚设（会起两份引擎抢端口）
      agentTrace('warn', '写 pid 失败：$e');
      // 拿不到锁文件（磁盘/权限）时宁可不拦，也不要打不开应用
      return true;
    }
  }

  /// 把已有实例的窗口提到前台。找不到就静默返回（下次点还会再试）。
  static void raiseExisting() {
    final targetPid = _readPid();
    if (targetPid == null || targetPid == pid) return;

    final hwnd = _findWindowByPid(targetPid);
    if (hwnd == 0) return;
    _activate(hwnd);
  }

  /// 等一会儿再找：第一个实例可能刚启动、窗口还没创建。
  static Future<void> raiseExistingWithRetry() async {
    for (var i = 0; i < 12; i++) {
      final targetPid = _readPid();
      if (targetPid != null && targetPid != pid) {
        final hwnd = _findWindowByPid(targetPid);
        if (hwnd != 0) {
          _activate(hwnd);
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  static int? _readPid() {
    if (_lockPid != null) return _lockPid;
    try {
      final text = File('${_stateDir()}${Platform.pathSeparator}app.pid')
          .readAsStringSync()
          .trim();
      return int.tryParse(text);
    } catch (_) {
      // 没有 pid 文件 = 第一次运行，正常

      return null;
    }
  }

  static String _stateDir() {
    try {
      return EngineLauncher.stateDir();
    } catch (_) {
      // 引擎目录还判断不出来（启动极早期）：退到临时目录，单实例锁仍可用
      final dir = '${Directory.systemTemp.path}${Platform.pathSeparator}snevol';
      try {
        Directory(dir).createSync(recursive: true);
      } catch (_) {
        // 临时目录也建不出来：锁文件写时会自己失败并落到 FileSystemException
      }
      return dir;
    }
  }

  // ---- Win32 ----

  static final DynamicLibrary _user32 = DynamicLibrary.open('user32.dll');
  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  static final int Function() _getDesktopWindow = _user32
      .lookupFunction<IntPtr Function(), int Function()>('GetDesktopWindow');
  static final int Function(int, int) _getWindow = _user32
      .lookupFunction<IntPtr Function(IntPtr, Uint32), int Function(int, int)>('GetWindow');
  static final int Function(int, Pointer<Uint32>) _getWindowPid =
      _user32.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint32>),
          int Function(int, Pointer<Uint32>)>('GetWindowThreadProcessId');
  static final int Function(int) _isVisible = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsWindowVisible');
  static final int Function(int) _isIconic = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsIconic');
  static final int Function(int, int) _showWindow = _user32
      .lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('ShowWindow');
  static final int Function(int) _bringToTop = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('BringWindowToTop');
  static final int Function(int) _setForeground = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('SetForegroundWindow');
  static final int Function(int) _windowTextLen = _user32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('GetWindowTextLengthW');
  static final Pointer<Void> Function(int, int) _globalAlloc = _kernel32
      .lookupFunction<Pointer<Void> Function(Uint32, IntPtr),
          Pointer<Void> Function(int, int)>('GlobalAlloc');

  static int _findWindowByPid(int targetPid) {
    final pidPtr = _globalAlloc(0x40, 4).cast<Uint32>();
    if (pidPtr.address == 0) return 0;
    try {
      var hwnd = _getWindow(_getDesktopWindow(), 5); // GW_CHILD
      while (hwnd != 0) {
        if (_isVisible(hwnd) != 0 && _windowTextLen(hwnd) > 0) {
          _getWindowPid(hwnd, pidPtr);
          if (pidPtr.value == targetPid) return hwnd;
        }
        hwnd = _getWindow(hwnd, 2); // GW_HWNDNEXT
      }
      return 0;
    } finally {
      _globalFree(pidPtr.cast());
    }
  }

  static final void Function(Pointer<Void>) _globalFree = _kernel32
      .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('GlobalFree');

  static void _activate(int hwnd) {
    if (_isIconic(hwnd) != 0) _showWindow(hwnd, 9); // SW_RESTORE
    _showWindow(hwnd, 5); // SW_SHOW
    _bringToTop(hwnd);
    _setForeground(hwnd); // 前台被系统拒绝时至少已经可见
  }
}
