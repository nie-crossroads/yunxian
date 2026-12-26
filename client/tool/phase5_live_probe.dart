import 'dart:io';

import 'package:yunxian/application/server_ports.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/server_prober.dart';
import 'package:yunxian/infrastructure/platform/single_instance.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';

// Explicit live check. Uses the saved preferred server without changing inputs.
Future<void> main() async {
  final source = AppPaths.resolve();
  final lock = SingleInstanceLock(source.instanceLockFile);
  if (!lock.tryAcquire()) throw StateError('请先退出云弦');
  try {
    if (await source.journalFile.exists()) throw StateError('请先恢复上次会话');
    final profile = (await JsonServerRepository(
      source.serversFile,
    ).list()).first;
    final root = await Directory.systemTemp.createTemp('yx-live-probe-');
    final paths = AppPaths(root: root, coreDir: source.coreDir);
    final prober = MihomoServerProber(
      paths: paths,
      keyStore: FileDeviceKeyStore(directory: source.keysDir),
    );
    try {
      final result = (await prober.probeLatency([profile])).single;
      stdout.writeln(
        'reachable=${result.reachable} latencyMs=${result.latencyMs}',
      );
      final speed = await prober.speedTest(profile);
      stdout.writeln(
        'ok=${speed.ok} bytes=${speed.bytes} elapsedMs=${speed.duration.inMilliseconds}',
      );
      if (!speed.ok) stdout.writeln(speed.detail);
      if (!result.reachable ||
          !speed.ok ||
          speed.bytes <= 0 ||
          speed.bytes > defaultSpeedTestMaxBytes ||
          speed.duration >
              defaultSpeedTestMaxDuration + const Duration(milliseconds: 100)) {
        exitCode = 1;
      }
    } finally {
      await prober.shutdown();
      final clean =
          !await paths.runtimeDir.exists() ||
          await paths.runtimeDir.list().isEmpty;
      stdout.writeln('runtimeClean=$clean');
      if (!clean) exitCode = 1;
      await root.delete(recursive: true);
    }
  } finally {
    lock.release();
  }
}
