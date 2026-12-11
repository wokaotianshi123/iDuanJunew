// ignore_for_file: avoid_print
/// Python 宿主进程（桌面端跑 `py:` 源用的那一半）。
///
/// 桌面端没有内嵌 CPython，`py` 源只能靠子进程：一个 CPython + `idj_py_host.py`，
/// 协议是逐行 JSON-RPC（与 guoappxp 的 `py_spider_host.py --rpc` 兼容，宿主可换）。
///
/// 这个文件**故意不依赖 Flutter**：它只用到 `dart:io`，所以能被
/// `prototypes/py-host/probe.dart` 直接 `dart run` 验证，不需要起模拟器。
/// 分发与随包的细节见 `docs/guoapp-compat/PY_HOST_ZH.md`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 宿主进程的运行时信息（来自 `status` 方法）。
class PyHostInfo {
  const PyHostInfo({required this.version, required this.executable});

  final String version;
  final String executable;

  @override
  String toString() => 'Python $version（$executable）';
}

/// 宿主侧失败：进程没起来、超时、协议错、脚本报错。
class PyHostException implements Exception {
  PyHostException(this.message, {this.code = 'py_host'});

  final String message;
  final String code;

  @override
  String toString() => 'PyHostException($code): $message';
}

/// 脚本向宿主发起的调用（`_idj_host.call`）。返回值原样回传给脚本的 `{"v": …}`。
typedef PyHostCallHandler = Future<Object?> Function(String name, Map<String, Object?> args);

/// 一个 Python 宿主进程。
///
/// 生命周期：`start` → 若干 `call` → `close`。进程崩了就按 [maxRestarts] 重启，
/// 重启后之前注册的脚本要重新 `call` 一次（宿主不保留已加载实例）。
class PyHost {
  PyHost._(this._process, this._onHostCall, this._maxRestarts) {
    _bind();
  }

  /// 启动宿主。
  ///
  /// [python] 是 python 可执行文件（桌面端由 [resolvePython] 给），
  /// [script] 是 `idj_py_host.py` 的绝对路径，
  /// [tvboxPy] 是 `shared/tvbox/py` 的绝对路径（`base.spider` 等脚本库），
  /// [onHostCall] 处理脚本发来的 `_idj_host.call`（http / html / local / log…）。
  static Future<PyHost> start({
    required String python,
    required String script,
    String? tvboxPy,
    PyHostCallHandler? onHostCall,
    int maxRestarts = 3,
    Duration handshake = const Duration(seconds: 20),
  }) async {
    final Process process;
    try {
      process = await Process.start(
        python,
        <String>[script, '--rpc'],
        environment: <String, String>{
          'PYTHONUTF8': '1',
          'PYTHONIOENCODING': 'utf-8',
          if (tvboxPy != null && tvboxPy.isNotEmpty) 'IDJ_TVBOX_PY': tvboxPy,
          ...Platform.environment,
        },
      );
    } on ProcessException catch (error) {
      throw PyHostException('宿主进程启动失败：${error.message}（$python）', code: 'py_spawn');
    }
    final host = PyHost._(process, onHostCall, maxRestarts);
    final reply = await host._send('status', const {}, timeout: handshake);
    final data = reply['data'];
    host.info = PyHostInfo(
      version: '${data is Map ? data['python'] ?? '?' : '?'}',
      executable: '${data is Map ? data['executable'] ?? python : python}',
    );
    return host;
  }

  final Process _process;
  final PyHostCallHandler? _onHostCall;
  final int _maxRestarts;

  /// 启动后可用；`status` 失败时为空。
  PyHostInfo? info;

  final Map<int, Completer<Map<String, Object?>>> _pending = {};
  final List<String> _logLines = [];

  /// stderr 只留最后这么多行：脚本把日志当进度条打时，UI 只需要尾部，
  /// 全量留着纯占内存。
  static const int _logLimit = 500;

  int _nextId = 1;
  int _restarts = 0;
  bool _closed = false;

  /// 脚本 `print` 出来的日志（宿主把它们全部导到 stderr）。
  List<String> get logs => List<String>.unmodifiable(_logLines);

  void _bind() {
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine, onError: (Object error) => _failAll('宿主 stdout 读失败：$error'));
    _process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((String line) {
      if (_logLines.length >= _logLimit) _logLines.removeAt(0);
      _logLines.add(line);
    });
    _process.exitCode.then((int code) {
      if (_closed) return;
      _restarts++; // 非预期退出，计入崩溃次数
      _failAll('宿主进程退出（code=$code）');
    });
  }

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    Map<String, Object?> message;
    try {
      message = (jsonDecode(line) as Map).cast<String, Object?>();
    } on FormatException {
      // 协议行被污染（脚本直接写了 stdout）：当日志留下，别中断。
      _logLines.add(line);
      return;
    }
    if (message.containsKey('host')) {
      _onHostRequest(message);
      return;
    }
    final id = message['id'];
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null) return;
    if (message['ok'] == true) {
      completer.complete(message);
    } else {
      completer.completeError(
        PyHostException('${message['error'] ?? '未知错误'}', code: 'py_script'),
      );
    }
  }

  Future<void> _onHostRequest(Map<String, Object?> message) async {
    final id = message['host'];
    final name = '${message['call'] ?? ''}';
    Map<String, Object?> args = const {};
    final rawArgs = message['args'];
    if (rawArgs is String && rawArgs.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawArgs);
        if (decoded is Map) args = decoded.cast<String, Object?>();
      } on FormatException {
        args = const {};
      }
    }
    Map<String, Object?> reply;
    try {
      final handler = _onHostCall;
      if (handler == null) {
        reply = <String, Object?>{'hostResult': id, 'ok': false, 'error': '宿主未注册 $name'};
      } else {
        final value = await handler(name, args);
        reply = <String, Object?>{'hostResult': id, 'ok': true, 'data': value};
      }
    } catch (error) {
      reply = <String, Object?>{'hostResult': id, 'ok': false, 'error': '$error'};
    }
    _writeLine(reply);
  }

  void _writeLine(Map<String, Object?> message) {
    if (_closed) return;
    try {
      _process.stdin.writeln(jsonEncode(message));
    } catch (_) {
      // 管道已断：由 exitCode 统一处理。
    }
  }

  void _failAll(String reason) {
    final exception = PyHostException(reason, code: 'py_died');
    final pending = List<Completer<Map<String, Object?>>>.of(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(exception);
    }
  }

  Future<Map<String, Object?>> _send(
    String method,
    Map<String, Object?> params, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    if (_closed) {
      return Future<Map<String, Object?>>.error(
        PyHostException('宿主已关闭', code: 'py_closed'),
      );
    }
    final id = _nextId++;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    _writeLine(<String, Object?>{'id': id, 'method': method, 'params': params});
    return completer.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      throw PyHostException('宿主 $method 超时（${timeout.inSeconds}s）', code: 'py_timeout');
    });
  }

  /// 静态校验脚本（语法 + 核心方法）。失败在 `data.ok == false`，不是异常。
  Future<Map<String, Object?>> validate(String source) async {
    final reply = await _send('validate', <String, Object?>{'source': source});
    final data = reply['data'];
    return data is Map ? data.cast<String, Object?>() : <String, Object?>{};
  }

  /// 调脚本动作。`request` 用 `action` 区分：categories / catalog / search / detail / resolve。
  Future<Map<String, Object?>> call(
    String path,
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final reply = await _send(
      'call',
      <String, Object?>{'path': path, 'request': request},
      timeout: timeout,
    );
    final data = reply['data'];
    return data is Map ? data.cast<String, Object?>() : <String, Object?>{'value': data};
  }

  Future<void> dispose(String path) async {
    await _send('dispose', <String, Object?>{'path': path});
  }

  Future<void> disposeAll() async {
    await _send('disposeAll', const {});
  }

  /// 是否还能用（进程在跑、未关闭）。
  bool get alive => !_closed;

  /// 已经重启过几次（诊断用）。
  int get restarts => _restarts;

  /// 还能不能再重启（超过上限就要报错让用户手动处理，别无限拉起进程）。
  bool get canRestart => _restarts < _maxRestarts;

  /// 关闭：先让宿主 dispose 全部实例，再结束进程；超时则强杀。
  Future<void> close({Duration grace = const Duration(seconds: 3)}) async {
    if (_closed) return;
    try {
      await _send('disposeAll', const {}, timeout: grace);
    } catch (_) {
      // 宿主已经不行了就算了，下面照杀。
    }
    _closed = true;
    _process.stdin.close().ignore();
    try {
      await _process.exitCode.timeout(grace);
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
    } finally {
      _failAll('宿主已关闭');
    }
  }
}

/// 找一个可用的 python 可执行文件。
///
/// 查找顺序（`docs/guoapp-compat/PY_HOST_ZH.md §3` 的落地实现）：
///   1. 环境变量 `IDJ_PYTHON`（诊断/开发用）
///   2. 随包运行时：`<exe 同级>/python/…`
///   3. macOS `.app` 里的 `Contents/Resources/python/…`
///   4. 系统 PATH 上的 `python3` / `python`（**降级方案**，版本不保证）
///
/// 返回 null 表示这台机器没有可用运行时——上层应报 `unsupported`，不要静默失败。
String? resolvePython({String? appDir}) {
  final override = Platform.environment['IDJ_PYTHON'];
  if (override != null && override.isNotEmpty && File(override).existsSync()) {
    return override;
  }
  final base = appDir ?? File(Platform.resolvedExecutable).parent.path;
  final exe = Platform.isWindows ? 'python.exe' : 'python3';
  final candidates = <String>[
    '$base/python/$exe',
    '$base/python/bin/$exe',
    '$base/../Resources/python/$exe',
    '$base/../Resources/python/bin/$exe',
    '$base/../Frameworks/python/bin/$exe',
  ];
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) return File(candidate).absolute.path;
  }
  final fromPath = _which(Platform.isWindows ? 'python' : 'python3') ??
      _which(Platform.isWindows ? 'py' : 'python');
  return fromPath;
}

String? _which(String name) {
  final path = Platform.environment['PATH'];
  if (path == null || path.isEmpty) return null;
  final separator = Platform.isWindows ? ';' : ':';
  final suffixes = Platform.isWindows ? <String>['.exe', '.bat', ''] : <String>[''];
  for (final dir in path.split(separator)) {
    if (dir.isEmpty) continue;
    for (final suffix in suffixes) {
      final candidate = File('$dir${Platform.pathSeparator}$name$suffix');
      if (candidate.existsSync()) return candidate.path;
    }
  }
  return null;
}
