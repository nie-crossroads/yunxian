// Run explicitly with flutter test tool/phase5_network_check_test.dart.
// Real kernel, saved user-owned server, isolated storage and in-memory registry.
// No Windows system proxy or TUN changes, no address or key in test output.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/extra_preferences.dart';
import 'package:yunxian/application/network_checks.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/server_prober.dart';
import 'package:yunxian/infrastructure/platform/single_instance.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/event_log.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import '../test/support/fakes.dart';

class _LoginPreferences extends ExtraPreferences {
  @override
  ExtraOptions build() => const ExtraOptions(autoConnect: true);
}

void main() {
  test('真实单机诊断与模拟登录自启（隔离系统设置）', () async {
    final source = AppPaths.resolve();
    final lock = SingleInstanceLock(source.instanceLockFile);
    expect(lock.tryAcquire(), isTrue, reason: '请先退出云弦');
    addTearDown(lock.release);
    expect(await source.journalFile.exists(), isFalse);
    final root = Directory.systemTemp.createTempSync('yx-network-check-');
    addTearDown(() => root.delete(recursive: true));
    final paths = AppPaths(root: root, coreDir: source.coreDir);
    final registry = MemoryRegistryStore();
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: SystemProxyAdapter(registry),
      servers: JsonServerRepository(source.serversFile),
      keyStore: FileDeviceKeyStore(directory: source.keysDir),
    );
    final prober = MihomoServerProber(paths: paths, keyStore: engine.keyStore);
    final log = EventLog(File('${paths.logsDir.path}/events.log'));
    final container = ProviderContainer(
      overrides: [
        extrasProvider.overrideWith(_LoginPreferences.new),
        loginLaunchProvider.overrideWithValue(true),
        networkEngineProvider.overrideWithValue(engine),
        eventLogProvider.overrideWithValue(log),
        serverCatalogProvider.overrideWithValue(engine.servers),
        serverProberProvider.overrideWithValue(prober),
      ],
    );
    final session = container.read(sessionProvider.notifier);
    addTearDown(() async {
      await session.shutdown();
      container.dispose();
      expect(await paths.journalFile.exists(), isFalse);
      expect(await paths.runtimeDir.list().isEmpty, isTrue);
    });
    final deadline = DateTime.now().add(const Duration(seconds: 50));
    while (DateTime.now().isBefore(deadline)) {
      final state = container.read(sessionProvider);
      if (state.running || state.phase == SessionPhase.failed) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final state = container.read(sessionProvider);
    expect(state.running, isTrue, reason: state.failure?.code.id);
    expect(state.tun, isFalse);
    expect(engine.mixedPort, isNotNull);
    final checks = container.read(networkChecksProvider);
    final active = await checks.run(full: true);
    await session.stop();
    expect(engine.proxy.observe().hasEnabledProxy, isFalse);
    final idle = await checks.run(full: true);
    final events = await log.recent();
    for (final report in [active, idle]) {
      for (final result in report) {
        stdout.writeln(
          '${identical(report, active) ? 'active' : 'idle'} ${result.event.name} ${result.outcome.name}',
        );
        if (result.address != null) {
          expect(events.contains(result.address!.address), isFalse);
        }
      }
    }
    expect(events.contains('autoConnect started'), isTrue);
    for (final report in [active, idle]) {
      expect(report.length, 6);
      expect(report.every((r) => r.outcome == Outcome.passed), isTrue);
      expect(report.last.address != null, isTrue);
    }
    expect(
      active.last.address!.address == idle.last.address!.address,
      isFalse,
      reason: '本机和目标服务器应使用不同出口',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
