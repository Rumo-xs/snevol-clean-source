import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// 找到（必要时拉起）引擎，返回它的地址与 token。
///
/// 之前双击 exe 只会去连 127.0.0.1:8787：有引擎就连上，没有就一直是「引擎未启动」。
/// 打包后的应用不能指望用户先开一个终端跑 dev.py，所以这里自己拉子进程。
///
/// 复用规则：
///   · 环境里给了 SNEVOL_PORT / SNEVOL_ENGINE_URL（dev.py 会传）→ 直接用，不抢端口；
///   · 否则探测默认 8787，**并且要求它带齐当前接口**才复用 —— 旧引擎少了新路由，
///     连上去只会到处 404，不如自己起一个；
///   · 都不满足 → 用随机端口 + 随机 token 拉起 engine/.venv 里的 Python。
class EngineEndpoint {
  const EngineEndpoint({
    required this.baseUrl,
    required this.token,
    this.spawned = false,
  });

  final String baseUrl;
  final String token;

  /// 是否由本进程拉起。退出时要负责关掉。
  final bool spawned;
}

class EngineLaunchError implements Exception {
  EngineLaunchError(this.message, {this.detail = ''});

  final String message;
  final String detail;

  @override
  String toString() => detail.isEmpty ? message : '$message\n$detail';
}

class EngineLauncher {
  static Process? _child;
  static String _lastLog = '';

  /// 当前进程拉起的引擎是否还活着。
  static bool get ownsRunningEngine => _child != null;

  /// 新接口越多，这个清单越能挡住「连上旧引擎到处 404」。
  static const _requiredRoutes = ['/v1/prefs', '/v1/projects/{pid}/chat'];

  static Future<EngineEndpoint> resolve({bool forceSpawn = false}) async {
    final env = Platform.environment;
    final envPort = env['SNEVOL_PORT'];
    final envUrl = env['SNEVOL_ENGINE_URL'];
    final envToken = env['SNEVOL_TOKEN'] ?? '';

    if (!forceSpawn) {
      // 1) dev.py 显式指定：端口与 token 都是它给的。
      //    但必须真的活着才用 —— 端口还在、引擎已经死了是最坑的一种状态：
      //    界面会一直显示「引擎未启动」，用户以为程序坏了。
      if (envUrl != null && envUrl.isNotEmpty && await _healthy(envUrl)) {
        return EngineEndpoint(baseUrl: envUrl, token: envToken);
      }
      if (envPort != null && envPort.isNotEmpty) {
        final url = 'http://127.0.0.1:$envPort';
        if (await _healthy(url)) {
          return EngineEndpoint(
            baseUrl: url,
            token: envToken.isNotEmpty ? envToken : '<DEV_TOKEN_PLACEHOLDER>',
          );
        }
      }

      // 2) 默认端口上已经有一个「够新」的引擎，就复用
      const fallback = 'http://127.0.0.1:8787';
      if (await _healthy(fallback) && await _complete(fallback, '<DEV_TOKEN_PLACEHOLDER>')) {
        return const EngineEndpoint(baseUrl: fallback, token: '<DEV_TOKEN_PLACEHOLDER>');
      }
    }

    // 3) 自己拉一个
    return _spawn();
  }

  static Future<bool> _healthy(String baseUrl) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 700)
      ..findProxy = ((_) => 'DIRECT');
    try {
      final req = await client.getUrl(Uri.parse('$baseUrl/health'));
      final resp = await req.close().timeout(const Duration(seconds: 2));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      // 预期内：引擎还没起来时探测必然失败，这是「不在」的答案，不是错误
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 旧引擎缺接口时不能复用：连上去等于把用户带进一堆 404。
  /// 顺带验一次鉴权：别人用别的 token 起的引擎，我们连上去只会满屏 401。
  static Future<bool> _complete(String baseUrl, String token) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 700)
      ..findProxy = ((_) => 'DIRECT');
    try {
      final req = await client.getUrl(Uri.parse('$baseUrl/openapi.json'));
      final resp = await req.close().timeout(const Duration(seconds: 3));
      final text = await utf8.decoder.bind(resp).join();
      final data = jsonDecode(text) as Map<String, dynamic>;
      final paths = (data['paths'] as Map?)?.keys.map((e) => '$e').toSet() ?? {};
      if (!_requiredRoutes.every(paths.contains)) return false;

      final probe = await client.getUrl(Uri.parse('$baseUrl/v1/providers'));
      probe.headers.set('x-snevol-token', token);
      final probeResp = await probe.close().timeout(const Duration(seconds: 3));
      await probeResp.drain<void>();
      return probeResp.statusCode == 200;
    } catch (_) {
      // 同 health：token 不对 / 未就绪都走这里，调用方据此决定是否重启
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<EngineEndpoint> _spawn() async {
    final engineDir = _findEngineDir();
    if (engineDir == null) {
      throw EngineLaunchError(
        '找不到引擎目录',
        detail: '在 exe 上层的 6 级目录里都没有 engine/snevol/main.py。\n'
            '如果是打包发出的版本，需要把 engine 放在 exe 同级目录；'
            '或者先运行一次 scripts\\dev.bat 生成 .venv。',
      );
    }
    final python = _findPython(engineDir);
    if (python == null) {
      throw EngineLaunchError(
        '找不到可用的 Python',
        detail: '期望 $engineDir\\.venv\\Scripts\\python.exe。\n'
            '先运行一次 scripts\\dev.bat，它会建好虚拟环境并装依赖。',
      );
    }

    final token = _randomToken();
    final home = _runtimeHome(engineDir);
    // 书库放在 exe 同级的 project/：一本书一个目录，目录名就是书名，拷走即带走
    final projectsDir = _projectsDir();
    final env = <String, String>{
      ...Platform.environment,
      'SNEVOL_HOME': home,
      'SNEVOL_PROJECTS_DIR': projectsDir,
      'SNEVOL_PARENT_PID': '$pid',
      'PYTHONIOENCODING': 'utf-8',
      'PYTHONUNBUFFERED': '1',
    };

    // 引擎实现可选：默认仍是 Python（稳），设 SNEVOL_ENGINE_IMPL=dart 且
    // `engine_dart/dist/snevol_engine.exe` 存在时改用 Dart 版。
    // 两者说的是同一套 HTTP 契约，界面无感；出问题改回环境变量即可，不用重装。
    final dartExe = _findDartEngine();
    final useDart = Platform.environment['SNEVOL_ENGINE_IMPL'] == 'dart' && dartExe != null;

    Process proc;
    try {
      proc = await Process.start(
        useDart ? dartExe : python,
        useDart
            ? ['--port', '0', '--token', token, '--projects', projectsDir, '--format', 'v2']
            : ['-m', 'snevol.main', '--port', '0', '--token', token],
        workingDirectory: useDart ? File(dartExe).parent.path : engineDir,
        environment: useDart ? {...env, 'SNEVOL_ASSETS_DIR': engineDir} : env,
        runInShell: false,
      );
    } on ProcessException catch (e) {
      throw EngineLaunchError(useDart ? '无法启动 Dart 引擎' : '无法启动 Python',
          detail: e.message);
    }
    _child = proc;
    _lastLog = '';

    // 引擎是子进程，崩了以后界面只剩一句「连接断开」。日志必须落盘，
    // 否则线上问题只能靠猜。和 dev.py 共用 .runtime/engine.log。
    IOSink? logSink;
    try {
      final logFile = File('$home${Platform.pathSeparator}engine.log');
      logSink = logFile.openWrite(mode: FileMode.append);
      logSink.writeln('\n===== ${DateTime.now().toIso8601String()} 由界面拉起 =====');
    } catch (_) {
      // 日志文件开不了：降级为不记，不能因此挡住启动
      logSink = null;
    }

    final portCompleter = Completer<int>();
    final log = StringBuffer();

    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      log.writeln(line);
      _trim(log);
      logSink?.writeln(line);
      if (portCompleter.isCompleted) return;
      final trimmed = line.trim();
      if (!trimmed.startsWith('{')) return;
      try {
        final data = jsonDecode(trimmed) as Map<String, dynamic>;
        if (data['event'] == 'ready' && data['port'] is int) {
          // Python 引擎的 json.dumps(8080.0) 会给 double —— `as int` 直接抛，
          // 而这里在 future 里，抛了就是"启动永远等不到端口"
          portCompleter.complete((data['port'] as num).toInt());
        }
      } catch (_) {
        // 不是握手行（引擎的普通输出），正常分支，忽略
      }
    });

    proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      log.writeln(line);
      _trim(log);
      logSink?.writeln(line);
    });

    proc.exitCode.then((code) {
      try {
        logSink?.writeln('===== 引擎退出 code=$code =====');
        logSink?.flush();
        logSink?.close();
      } catch (_) {
        // 进程已退，流可能已断：清理路径，无需上报
      }
      if (!portCompleter.isCompleted) {
        portCompleter.completeError(EngineLaunchError(
          '引擎启动失败（退出码 $code）',
          detail: _tail(log),
        ));
      }
    });

    int port;
    try {
      port = await portCompleter.future.timeout(const Duration(seconds: 30));
    } on TimeoutException {
      _lastLog = _tail(log);
      proc.kill();
      _child = null;
      throw EngineLaunchError('引擎 30 秒内没有就绪', detail: _tail(log));
    }

    final baseUrl = 'http://127.0.0.1:$port';
    if (!await _healthy(baseUrl)) {
      _lastLog = _tail(log);
      throw EngineLaunchError('引擎已启动但健康检查失败', detail: _tail(log));
    }
    return EngineEndpoint(baseUrl: baseUrl, token: token, spawned: true);
  }

  static void _trim(StringBuffer log) {
    if (log.length > 8000) {
      final text = log.toString();
      log
        ..clear()
        ..write(text.substring(text.length - 4000));
    }
  }

  static String _tail(StringBuffer log) {
    final lines = log.toString().trim().split('\n');
    return lines.length <= 12 ? lines.join('\n') : lines.sublist(lines.length - 12).join('\n');
  }

  /// exe 往上找 engine/snevol/main.py；也支持环境变量指定。
  /// 给进程内引擎用：它需要知道 `engine/` 在哪，才能读到内置厂商与提示词。
  static String? findEngineDir() => _findEngineDir();

  static String? _findEngineDir() {
    final env = Platform.environment['SNEVOL_ENGINE_DIR'];
    if (env != null && env.isNotEmpty && _isEngine(env)) return env;

    var dir = File(Platform.resolvedExecutable).parent;
    for (var i = 0; i < 7; i++) {
      final candidate = Directory('${dir.path}${Platform.pathSeparator}engine');
      if (_isEngine(candidate.path)) return candidate.path;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    final cwd = Directory.current.path;
    final local = '$cwd${Platform.pathSeparator}engine';
    return _isEngine(local) ? local : null;
  }

  static bool _isEngine(String path) =>
      File('$path${Platform.pathSeparator}snevol${Platform.pathSeparator}main.py').existsSync();

  /// Dart 版引擎（`dart compile exe` 产物）。找不到就返回 null，调用方退回 Python。
  static String? _findDartEngine() {
    final engineDir = _findEngineDir();
    if (engineDir == null) return null;
    final sep = Platform.pathSeparator;
    final repoRoot = Directory(engineDir).parent.path;
    final exe = [repoRoot, 'engine_dart', 'dist', 'snevol_engine.exe'].join(sep);
    return File(exe).existsSync() ? exe : null;
  }

  static String? _findPython(String engineDir) {
    final sep = Platform.pathSeparator;
    final venv = [engineDir, '.venv', 'Scripts', 'python.exe'].join(sep);
    if (File(venv).existsSync()) return venv;
    final env = Platform.environment['SNEVOL_ENGINE_PYTHON'];
    if (env != null && env.isNotEmpty && File(env).existsSync()) return env;
    return null;
  }

  /// 仓库布局下把运行态放在 `repo/.runtime`，和 dev.py 完全一致 ——
  /// 否则双击 exe 拉起的引擎会去读 %LOCALAPPDATA%，用户会以为项目丢了。
  /// 书库放在仓库根的 project/：一眼能找到、能备份、能拷给别人，
  /// 也不会被 `flutter clean` 连带删掉（exe 所在的 build 目录会被清）。
  /// 找不到仓库（例如把 exe 单独拷走）时退回 exe 同级。
  /// 书库根目录。本地引擎（进程内）也用这一个 —— 两边指的不是同一个目录，
  /// 用户就会觉得「书没了」。
  static String projectsDir() => _projectsDir();

  static String _projectsDir() {
    final sep = Platform.pathSeparator;
    final engineDir = _findEngineDir();
    final base = engineDir != null
        ? Directory(engineDir).parent.path
        : File(Platform.resolvedExecutable).parent.path;
    final dir = '$base${sep}project';
    try {
      Directory(dir).createSync(recursive: true);
    } catch (e) {
      // 目录建不出来 = 之后所有落盘都会失败，而且报错点离这里很远，
      // 所以这里必须留一条（用 stderr：此时日志路径本身可能就是坏的）
      stderr.writeln('[launch] 建目录失败 $dir：$e');
    }
    return dir;
  }

  static String _runtimeHome(String engineDir) {
    final repo = Directory(engineDir).parent.path;
    final home = '$repo${Platform.pathSeparator}.runtime';
    try {
      Directory(home).createSync(recursive: true);
    } catch (e) {
      stderr.writeln('[launch] 建运行目录失败 $home：$e');
    }
    return home;
  }

  static String _randomToken() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(24, (_) => rnd.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// 退出时关掉自己拉起的引擎；复用别人的不要动。
  static void stop() {
    final proc = _child;
    _child = null;
    if (proc == null) return;
    try {
      proc.kill();
    } catch (_) {
      // 进程可能已经退了；杀不动说明目的已达成
    }
  }

  /// 界面自己的状态目录（单实例锁、pid 文件）。和引擎的 SNEVOL_HOME 同处。
  static String stateDir() {
    final engineDir = _findEngineDir();
    if (engineDir != null) return _runtimeHome(engineDir);
    final sep = Platform.pathSeparator;
    final dir = '${File(Platform.resolvedExecutable).parent.path}${sep}state';
    try {
      Directory(dir).createSync(recursive: true);
    } catch (e) {
      // 目录建不出来 = 之后所有落盘都会失败，而且报错点离这里很远，
      // 所以这里必须留一条（用 stderr：此时日志路径本身可能就是坏的）
      stderr.writeln('[launch] 建目录失败 $dir：$e');
    }
    return dir;
  }

  /// 启动失败时给界面看的最后一段日志。
  static String get lastLog => _lastLog;
}
