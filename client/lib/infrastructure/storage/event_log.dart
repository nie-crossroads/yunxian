import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/system_signals.dart';
import '../../domain/engine.dart';
import '../../domain/session.dart';

final eventLogProvider = Provider<EventLog>((ref) => EventLog());

enum RuntimeEvent {
  login,
  autoConnect,
  recovery,
  session,
  network,
  diagnostics,
  core,
  geo,
  dns,
  intake,
  server,
  publicIp,
  quota,
  exitProbe,
  healthCheck,
  serverSwitch,
}

enum Outcome {
  started,
  passed,
  partial,
  failed,
  skipped,
  timeout,
  cancelled,
  waiting,
  disabled,
}

/// Only fixed codes, timestamps and counters may reach the support log.
/// Never store exception text, server metadata, addresses or response bodies.
class EventLog {
  EventLog([this.file]);
  static const _rotationBytes = 65536;
  final File? file;
  Future<void> _pending = Future.value();
  bool writeFailed = false;

  void record(
    RuntimeEvent event,
    Outcome outcome, {
    SessionPhase? phase,
    FailureCode? failure,
    FailureStep? step,
    SystemSignalKind? signal,
    int? attempt,
    int? threshold,
    int? elapsedMs,
    int? status,
  }) {
    final target = file;
    if (target == null) return;
    final line = [
      DateTime.now().toUtc().toIso8601String(),
      event.name,
      outcome.name,
      if (phase != null) phase.name,
      if (signal != null) signal.name,
      if (attempt != null) 'attempt=$attempt',
      if (failure != null) failure.id,
      if (step != null) step.id,
      if (threshold != null) 'threshold=$threshold%',
      if (elapsedMs != null && elapsedMs >= 0 && elapsedMs < 1000000)
        'elapsed_ms=$elapsedMs',
      if (status != null && status >= 100 && status < 600) 'status=$status',
    ].join(' ');
    _pending = _pending.then((_) async {
      try {
        await target.parent.create(recursive: true);
        if (await target.exists() && await target.length() >= _rotationBytes) {
          await target.rename('${target.path}.1');
        }
        await target.writeAsString(
          '$line\n',
          mode: FileMode.append,
          flush: true,
        );
        writeFailed = false;
      } catch (_) {
        writeFailed = true;
      }
    });
  }

  Future<void> flush() => _pending;

  // The settings dialog and its clipboard action share this read boundary.
  // A file replaced or edited outside the app must not leak arbitrary text.
  static final _lineFormat = RegExp(
    r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}(?:\d{3})?Z)'
    ' (?:${RuntimeEvent.values.map((e) => e.name).join('|')})'
    ' (?:${Outcome.values.map((e) => e.name).join('|')})'
    '(?: (?:${SessionPhase.values.map((e) => e.name).join('|')}))?'
    '(?: (?:${SystemSignalKind.values.map((e) => e.name).join('|')}))?'
    r'(?: attempt=[1-9]\d{0,8})?'
    '(?: (?:${FailureCode.values.map((e) => e.id).join('|')}))?'
    '(?: (?:${FailureStep.values.map((e) => e.id).join('|')}))?'
    r'(?: threshold=(?:80|100)%)?'
    r'(?: elapsed_ms=\d{1,6})?'
    r'(?: status=[1-5]\d\d)?$',
  );

  static bool _isSafe(String line) {
    final stamp = _lineFormat.firstMatch(line)?.group(1);
    return stamp != null &&
        DateTime.tryParse(stamp)?.toIso8601String() == stamp;
  }

  Future<String> recent() async {
    await flush();
    final target = file;
    if (target == null) return '当前环境未启用本地日志。';
    if (writeFailed) return '日志写入失败，请检查本机数据目录权限。';
    try {
      if (!await target.exists()) return '暂无记录。';
      // Rotation is checked before each append, allowing one final record.
      if (await target.length() > _rotationBytes + 256) return '日志大小异常。';
      final lines = (await target.readAsLines()).reversed
          .where(_isSafe)
          .take(100);
      return lines.isEmpty ? '暂无可显示的日志。' : lines.join('\n');
    } catch (_) {
      return '无法读取日志，请检查文件权限。';
    }
  }
}
