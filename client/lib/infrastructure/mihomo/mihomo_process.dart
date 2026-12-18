import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Abstraction over a running kernel process so lifecycle logic can be tested
/// with a fake process as well as the real Mihomo executable.
abstract interface class CoreProcessHandle {
  int get pid;
  Stream<String> get output;
  List<String> get recentOutput;
  Future<int> get exitCode;
  void kill();
}

abstract interface class CoreProcessLauncher {
  Future<CoreProcessHandle> start({
    required String executable,
    required List<String> arguments,
    required String workingDirectory,
  });
}

class CoreProcessStartException implements Exception {
  const CoreProcessStartException(this.message, [this.cause]);
  final String message;
  final Object? cause;
  @override
  String toString() => 'CoreProcessStartException($message)';
}

class IoCoreProcessHandle implements CoreProcessHandle {
  IoCoreProcessHandle(this._process, {this.onExit});

  final Process _process;
  final void Function()? onExit;
  final List<String> _recent = [];
  final StreamController<String> _lines = StreamController<String>.broadcast();

  @override
  int get pid => _process.pid;

  @override
  Stream<String> get output => _lines.stream;

  @override
  List<String> get recentOutput => List.unmodifiable(_recent);

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  void kill() {
    try {
      _process.kill(ProcessSignal.sigterm);
    } catch (_) {
      // Already gone.
    }
  }

  void _attach() {
    void add(String line) {
      if (line.isEmpty) return;
      _recent.add(line);
      if (_recent.length > 200) _recent.removeAt(0);
      if (!_lines.isClosed) _lines.add(line);
    }

    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(add, onError: (_) {});
    _process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(add, onError: (_) {});
    _process.exitCode.then((_) {
      // Allow pending stdout events to flush before closing the stream.
      Future<void>.delayed(const Duration(milliseconds: 20), () {
        if (!_lines.isClosed) unawaited(_lines.close());
        onExit?.call();
      });
    });
  }
}

class IoCoreProcessLauncher implements CoreProcessLauncher {
  @override
  Future<CoreProcessHandle> start({
    required String executable,
    required List<String> arguments,
    required String workingDirectory,
  }) async {
    try {
      final process = await Process.start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        runInShell: false,
      );
      final handle = IoCoreProcessHandle(process);
      handle._attach();
      return handle;
    } on ProcessException catch (error) {
      throw CoreProcessStartException('无法启动内核进程', error);
    } catch (error) {
      throw CoreProcessStartException('无法启动内核进程', error);
    }
  }
}
