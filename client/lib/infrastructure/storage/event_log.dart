import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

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
  final File? file;
  Future<void> _pending = Future.value();
  bool writeFailed = false;

  void record(
    RuntimeEvent event,
    Outcome outcome, {
    SessionPhase? phase,
    FailureCode? failure,
    FailureStep? step,
    Enum? signal,
    int? attempt,
    int? threshold,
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
    ].join(' ');
    _pending = _pending.then((_) async {
      try {
        await target.parent.create(recursive: true);
        if (await target.exists() && await target.length() >= 65536) {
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

  Future<String> recent() async {
    await flush();
    final target = file;
    if (target == null) return '当前环境未启用本地日志。';
    if (writeFailed) return '日志写入失败，请检查本机数据目录权限。';
    try {
      if (!await target.exists()) return '暂无记录。';
      return (await target.readAsLines()).reversed.take(100).join('\n');
    } catch (_) {
      return '无法读取日志，请检查文件权限。';
    }
  }
}
