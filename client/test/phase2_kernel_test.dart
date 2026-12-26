import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/control_client.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_process.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'support/fakes.dart';

Directory _coreDir() {
  final cwd = Directory.current.path;
  for (final path in [
    '$cwd${Platform.pathSeparator}assets${Platform.pathSeparator}core',
    '$cwd${Platform.pathSeparator}client${Platform.pathSeparator}assets${Platform.pathSeparator}core',
  ]) {
    final dir = Directory(path);
    if (File('${dir.path}${Platform.pathSeparator}manifest.json')
        .existsSync()) {
      return dir.absolute;
    }
  }
  throw StateError('测试需要已抓取的 client/assets/core 资源（当前目录 $cwd）');
}

class SimulatedTunControl extends ControlClient {
  SimulatedTunControl({required super.port, required super.secret});

  bool tunEnabled = false;
  final tunChanges = <bool>[];

  @override
  Future<void> patchConfigs(Map<String, Object?> patch) async {
    final tun = patch['tun'];
    if (tun is Map && tun['enable'] is bool) {
      tunEnabled = tun['enable'] as bool;
      tunChanges.add(tunEnabled);
      if (!tunEnabled) await super.patchConfigs(patch);
      return;
    }
    await super.patchConfigs(patch);
  }

  @override
  Future<Map<String, dynamic>> configs() async => {
    ...await super.configs(),
    'tun': {'enable': tunEnabled},
  };
}

void main() {
  late Directory coreDir;

  setUpAll(() {
    coreDir = _coreDir();
  });

  test('出口探测可等待超过普通控制请求的超时', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = ControlClient(
      port: server.port,
      secret: 'test-token',
      timeout: const Duration(milliseconds: 250),
    );
    addTearDown(() async {
      client.close();
      await server.close(force: true);
    });
    final requests = <Uri>[];
    server.listen((request) async {
      requests.add(request.uri);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      request.response.write('{"delay":500}');
      await request.response.close();
    });

    expect(
      await client.proxyDelay(
        'YUNXIAN-EXIT',
        url: Uri.parse('https://example.test/'),
        timeout: const Duration(seconds: 1),
      ),
      500,
    );
    expect(requests.single.queryParameters['timeout'], '1000');
    await expectLater(client.version(), throwsA(isA<TimeoutException>()));
  });

  test('版本探测必须正常退出并返回完整的固定版本号', () {
    const version = 'v1.19.35';
    expect(
      const CoreVersionProbe(
        exitCode: 5,
        stdout: 'Mihomo v1.19.35',
      ).matches(version),
      isFalse,
    );
    expect(
      const CoreVersionProbe(
        exitCode: 0,
        stdout: 'Mihomo v1.19.350',
      ).matches(version),
      isFalse,
    );
    expect(
      const CoreVersionProbe(
        exitCode: 0,
        stderr: 'Mihomo v1.19.35',
        stdout: '\r\n',
      ).matches(version),
      isTrue,
    );
  });

  test('固定内核与区域数据的清单、版本和校验全部核对', () async {
    final root = Directory.systemTemp.createTempSync('yunxian-core-check-');
    addTearDown(() => root.deleteSync(recursive: true));
    final paths = AppPaths(root: root, coreDir: coreDir);
    final locator = CoreLocator(paths);
    final manifest = locator.loadManifest();
    expect(manifest, isNotNull);
    expect(manifest!.version, 'v1.19.35');
    expect(manifest.license, contains('GPL-3.0'));
    final verification = await locator.verify();
    expect(verification.ok, isTrue, reason: verification.detail);
    expect(verification.binaryOk, isTrue);
    expect(verification.versionOk, isTrue);
    expect(verification.versionOutput, contains('v1.19.35'));
    expect(verification.geoOk, isTrue);
    expect(
      verification.geo.map((g) => g.name),
      containsAll(['geosite.dat', 'country.mmdb']),
    );

    final prepared = await locator.prepareHome();
    expect(prepared.ok, isTrue);
    for (final info in manifest.geoFiles) {
      final target = File(
        '${paths.homeDir.path}${Platform.pathSeparator}${info.name}',
      );
      expect(target.existsSync(), isTrue);
      expect(CoreLocator.sha256OfFile(target), info.sha256);
    }

    // A modified executable is rejected rather than silently used.
    final tampered = Directory.systemTemp.createTempSync('yunxian-bad-core-');
    addTearDown(() => tampered.deleteSync(recursive: true));
    final exe = File('${coreDir.path}${Platform.pathSeparator}mihomo.exe');
    File('${tampered.path}${Platform.pathSeparator}mihomo.exe')
        .writeAsBytesSync([...exe.readAsBytesSync().sublist(0, 4096), 0]);
    File('${coreDir.path}${Platform.pathSeparator}manifest.json')
        .copySync('${tampered.path}${Platform.pathSeparator}manifest.json');
    final bad = await CoreLocator(AppPaths(root: root, coreDir: tampered))
        .verify();
    expect(bad.ok, isFalse);
    expect(bad.binaryOk, isFalse);
    expect(bad.detail, contains('校验'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('AppPaths 解析发布目录 next-to-exe/core 与环境覆盖', () {
    final temp = Directory.systemTemp.createTempSync('yunxian-paths-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final bin = Directory('${temp.path}${Platform.pathSeparator}bin')
      ..createSync();
    final core = Directory('${bin.path}${Platform.pathSeparator}core')
      ..createSync();
    File('${core.path}${Platform.pathSeparator}manifest.json')
        .writeAsStringSync('{}');
    final resolved = AppPaths.resolve(
      environment: {
        'LOCALAPPDATA': '${temp.path}${Platform.pathSeparator}local',
      },
      currentDirectory: '${temp.path}${Platform.pathSeparator}elsewhere',
      executablePath: '${bin.path}${Platform.pathSeparator}yunxian.exe',
    );
    expect(resolved.coreDir.path.toLowerCase(), core.path.toLowerCase());
    expect(
      resolved.root.path.toLowerCase(),
      '${temp.path}${Platform.pathSeparator}local${Platform.pathSeparator}Yunxian'
          .toLowerCase(),
    );
    expect(resolved.homeDir.path, contains('mihomo'));
    expect(resolved.runtimeDir.path, contains('runtime'));

    final override = AppPaths.resolve(
      environment: {
        'LOCALAPPDATA': '${temp.path}${Platform.pathSeparator}local',
        'YUNXIAN_APP_DATA': '${temp.path}${Platform.pathSeparator}appdata',
        'YUNXIAN_CORE_DIR': '${temp.path}${Platform.pathSeparator}missing-core',
      },
      currentDirectory: Directory.current.path,
      executablePath: '${bin.path}${Platform.pathSeparator}yunxian.exe',
    );
    expect(override.coreDir.path, contains('missing-core'));
    expect(override.root.path, contains('appdata'));
  });

  test('真实内核：直连模式应用系统代理、采集真实统计、退出逐项恢复', () async {
    final root = Directory.systemTemp.createTempSync('yunxian-engine-direct-');
    final paths = AppPaths(root: root, coreDir: coreDir);
    final registry = MemoryRegistryStore()
      ..seed(internetSettingsKey, {
        'ProxyEnable': const RegistryValue.dword(0),
        'ProxyServer': const RegistryValue.string('old.proxy:3128'),
      });
    late ControlClient control;
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: SystemProxyAdapter(registry),
      clientFactory: (port, secret) =>
          control = ControlClient(port: port, secret: secret),
      tickInterval: const Duration(milliseconds: 150),
      startupTimeout: const Duration(seconds: 12),
    );
    final events = <EngineEvent>[];
    final subscription = engine.events.listen(events.add);
    addTearDown(() async {
      await subscription.cancel();
      await engine.stop(1);
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    final snapshot = await engine.inspect();
    expect(snapshot?.ready, isTrue, reason: snapshot?.detail);
    expect(snapshot?.coreVersion, 'v1.19.35');

    final plan = const SessionPlan(
      sessionId: 1,
      revision: 1,
      mode: RouteMode.direct,
      tun: false,
      proxy: true,
      lan: false,
    );
    await engine.activate(plan);
    final tun = (await control.configs())['tun'] as Map;
    expect(tun['enable'], isFalse);
    expect(tun['strict-route'], isTrue);

    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(1),
    );
    final server =
        registry.read(internetSettingsKey, 'ProxyServer')!.value as String;
    expect(server, startsWith('127.0.0.1:'));
    expect(
      registry.read(internetSettingsKey, 'ProxyOverride'),
      const RegistryValue.string(defaultProxyBypass),
    );
    expect(await engine.probeExit(), isNull);
    registry.write(
      internetSettingsKey,
      'ProxyEnable',
      const RegistryValue.dword(0),
    );
    await expectLater(
      engine.probeExit(),
      throwsA(
        isA<EngineFailure>().having(
          (error) => error.code,
          'code',
          FailureCode.systemProxyFailed,
        ),
      ),
    );
    registry.write(
      internetSettingsKey,
      'ProxyEnable',
      const RegistryValue.dword(1),
    );
    // Temporary secret config is removed once the kernel loaded it.
    expect(paths.runtimeDir.listSync(), isEmpty);
    final journal = RecoveryJournal(paths.journalFile);
    final active = await journal.load();
    expect(active, isNotNull);
    expect(active!.core!.pid, greaterThan(0));
    expect(active.runtimeFiles, isEmpty);
    final pid = active.core!.pid;
    expect(
      await const WindowsProcessInspector().belongsTo(
        pid,
        active.core!.path.replaceAll('\\', '/'),
      ),
      isTrue,
    );

    final other = WindowsNetworkEngine(
      paths: paths,
      proxy: SystemProxyAdapter(registry),
    );
    expect((await other.recoverPending()).hadJournal, isFalse);
    await expectLater(
      other.activate(plan),
      throwsA(
        isA<EngineFailure>().having(
          (error) => error.code,
          'code',
          FailureCode.sessionInUse,
        ),
      ),
    );
    expect((await journal.load())?.core?.pid, pid);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(1),
    );

    // Let the traffic ticker sample twice; totals from the kernel are accepted.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final ready = events.whereType<EngineReadyEvent>().single;
    expect(ready.effectiveProxy, isTrue);
    expect(ready.effectiveTun, isFalse);
    expect(ready.mode, RouteMode.direct);
    expect(ready.latencyMs, isNull);
    expect(events.whereType<EngineTrafficEvent>(), isNotEmpty);
    expect(
      events.whereType<EngineTrafficEvent>().last.traffic.rxTotal,
      greaterThanOrEqualTo(0),
    );

    final report = await engine.stop(1);
    expect(report?.hasPending, isFalse);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('old.proxy:3128'),
    );
    expect(registry.read(internetSettingsKey, 'ProxyOverride'), isNull);
    expect(await RecoveryJournal(paths.journalFile).load(), isNull);
    expect(registry.notifications, greaterThanOrEqualTo(2));
    // The spawned kernel is gone.
    expect(
      await const WindowsProcessInspector().belongsTo(
        pid,
        '${coreDir.path}\\mihomo.exe',
      ),
      isFalse,
    );

    // Normal mode without any configured server fails before touching settings.
    final notificationsBefore = registry.notifications;
    await expectLater(
      engine.activate(
        const SessionPlan(
          sessionId: 2,
          revision: 2,
          mode: RouteMode.global,
          tun: false,
          proxy: true,
          lan: true,
        ),
      ),
      throwsA(
        isA<EngineFailure>()
            .having((e) => e.code, 'code', FailureCode.serverMissing)
            .having((e) => e.retryable, 'retryable', isFalse),
      ),
    );
    expect(registry.notifications, notificationsBefore, reason: '失败前未修改系统代理');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('崩溃恢复：核对进程归属、删除临时配置并仅恢复仍然归属云弦的项', () async {
    final root = Directory.systemTemp.createTempSync('yunxian-crash-');
    final paths = AppPaths(root: root, coreDir: coreDir);
    final registry = MemoryRegistryStore()
      ..seed(internetSettingsKey, {
        'ProxyEnable': const RegistryValue.dword(0),
        'ProxyServer': const RegistryValue.string('old.proxy:3128'),
      });
    final adapter = SystemProxyAdapter(registry);
    final runtime = File(
      '${paths.runtimeDir.path}${Platform.pathSeparator}session-9-1-leftover.yaml',
    );
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    await paths.runtimeDir.create(recursive: true);
    runtime.writeAsStringSync('secret leftover: private-key');
    final record = RecoveryRecord(
      sessionId: 9,
      createdAt: DateTime.now(),
      runtimeFiles: [runtime.path],
      mixedPort: 17891,
      subKey: internetSettingsKey,
      items: adapter.buildItems(port: 17891),
      core: CoreOwnership(
        pid: 4242,
        path: '${coreDir.path}\\mihomo.exe',
        home: paths.homeDir.path,
      ),
    );
    final journal = RecoveryJournal(paths.journalFile);
    await journal.save(record);
    adapter.apply(record);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(1),
    );

    final inspector = FakeProcessInspector()
      ..images[4242] = '${coreDir.path}\\mihomo.exe';
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: adapter,
      journal: journal,
      processes: inspector,
    );
    final report = await engine.recoverPending();
    expect(report.hadJournal, isTrue);
    expect(report.hasPending, isFalse);
    expect(report.coreStopped, isTrue);
    expect(inspector.terminated, [4242]);
    expect(runtime.existsSync(), isFalse);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
    );
    expect(
      registry.read(internetSettingsKey, 'ProxyServer'),
      const RegistryValue.string('old.proxy:3128'),
    );
    expect(registry.read(internetSettingsKey, 'ProxyOverride'), isNull);
    expect(await RecoveryJournal(paths.journalFile).load(), isNull);
    // Repeated recovery after success is a no-op.
    final again = await engine.recoverPending();
    expect(again.hadJournal, isFalse);
    expect(inspector.terminated, [4242]);
  });

  test('崩溃恢复：PID 已被其他程序复用时不会终止该进程，但仍恢复系统代理', () async {
    final root = Directory.systemTemp.createTempSync('yunxian-crash-foreign-');
    final paths = AppPaths(root: root, coreDir: coreDir);
    final registry = MemoryRegistryStore()
      ..seed(internetSettingsKey, {
        'ProxyEnable': const RegistryValue.dword(0),
      });
    final adapter = SystemProxyAdapter(registry);
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final record = RecoveryRecord(
      sessionId: 10,
      createdAt: DateTime.now(),
      mixedPort: 17892,
      subKey: internetSettingsKey,
      items: adapter.buildItems(port: 17892),
      core: CoreOwnership(pid: 5151, path: '${coreDir.path}\\mihomo.exe'),
    );
    final journal = RecoveryJournal(paths.journalFile);
    await journal.save(record);
    adapter.apply(record);
    final inspector = FakeProcessInspector()
      ..images[5151] = r'C:\Windows\notepad.exe';
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: adapter,
      journal: journal,
      processes: inspector,
    );
    final report = await engine.recoverPending();
    expect(inspector.terminated, isEmpty);
    expect(report.coreStopped, isFalse);
    expect(report.skippedForeignProcess, isTrue);
    expect(report.hasPending, isFalse);
    expect(
      registry.read(internetSettingsKey, 'ProxyEnable'),
      const RegistryValue.dword(0),
    );
    expect(await RecoveryJournal(paths.journalFile).load(), isNull);
  });

  test('崩溃恢复：内核终止和临时配置删除失败可分别重试', () async {
    final root = await Directory.systemTemp.createTemp('yunxian-retry-');
    addTearDown(() => root.delete(recursive: true));
    final paths = AppPaths(root: root, coreDir: coreDir);
    final journal = RecoveryJournal(paths.journalFile);
    final blockedPath = '${paths.runtimeDir.path}\\session-blocked.yaml';
    // A directory in place of the test file reliably rejects File.delete.
    await Directory(blockedPath).create(recursive: true);
    await journal.save(
      RecoveryRecord(
        sessionId: 1,
        createdAt: DateTime.now(),
        core: const CoreOwnership(pid: 42, path: 'mihomo.exe'),
        tunActive: true,
        runtimeFiles: [blockedPath],
      ),
    );
    final inspector = FakeProcessInspector()
      ..images[42] = 'mihomo.exe'
      ..allowTermination = false;
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: SystemProxyAdapter(MemoryRegistryStore()),
      processes: inspector,
    );

    final first = await engine.recoverPending();
    expect(first.hasPending, isTrue);
    expect(first.items.map((item) => item.kind), [
      RecoveryItemKind.coreProcess,
      RecoveryItemKind.runtimeConfig,
    ]);
    final record = (await journal.load())!;
    expect(record.core?.pid, 42);
    expect(record.tunActive, isTrue);
    expect(record.runtimeFiles, [blockedPath]);

    inspector.allowTermination = true;
    final second = await engine.retryRecovery();
    expect(second.coreStopped, isTrue);
    expect(second.items.single.kind, RecoveryItemKind.runtimeConfig);
    expect((await journal.load())?.core, isNull);

    await Directory(blockedPath).delete();
    await File(blockedPath).writeAsString('synthetic configuration');
    expect((await engine.retryRecovery()).hasPending, isFalse);
    expect(await File(blockedPath).exists(), isFalse);
    expect(await journal.load(), isNull);
    expect(inspector.terminated, [42, 42]);
  });

  test('真实内核：混合端口已占用时分类为端口冲突且不改代理', () async {
    final root = await Directory.systemTemp.createTemp(
      'yunxian-port-conflict-',
    );
    final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final ports = [occupied.port, reservation.port].iterator;
    await reservation.close();
    final proxy = SystemProxyAdapter(MemoryRegistryStore());
    final engine = WindowsNetworkEngine(
      paths: AppPaths(root: root, coreDir: coreDir),
      proxy: proxy,
      portAllocator: () async {
        ports.moveNext();
        return ports.current;
      },
    );
    addTearDown(() async {
      await engine.stop(1);
      await occupied.close();
      await root.delete(recursive: true);
    });
    await expectLater(
      engine.activate(
        const SessionPlan(
          sessionId: 1,
          revision: 1,
          mode: RouteMode.direct,
          tun: false,
          proxy: true,
          lan: true,
        ),
      ),
      throwsA(
        isA<EngineFailure>().having(
          (error) => error.code,
          'code',
          FailureCode.portConflict,
        ),
      ),
    );
    expect(proxy.observe().hasEnabledProxy, isFalse);
  });

  for (final keepProxy in [false, true]) {
    test('双开关闭一个入口，保留${keepProxy ? '系统代理' : 'TUN'}和内核', () async {
      final root = await Directory.systemTemp.createTemp('yunxian-hot-remove-');
      final paths = AppPaths(root: root, coreDir: coreDir);
      final proxy = SystemProxyAdapter(MemoryRegistryStore());
      final controllers = <SimulatedTunControl>[];
      final engine = WindowsNetworkEngine(
        paths: paths,
        proxy: proxy,
        clientFactory: (port, secret) {
          final client = SimulatedTunControl(port: port, secret: secret);
          controllers.add(client);
          return client;
        },
      );
      addTearDown(() async {
        await engine.stop(42);
        await root.delete(recursive: true);
      });
      const initial = SessionPlan(
        sessionId: 42,
        revision: 1,
        mode: RouteMode.direct,
        tun: true,
        proxy: true,
        lan: true,
      );
      await engine.activate(initial);
      final journal = RecoveryJournal(paths.journalFile);
      final before = (await journal.load())!;
      expect(proxy.observe().hasEnabledProxy, isTrue);
      StreamIterator<String>? responseLines;
      final finishResponse = Completer<void>();
      if (keepProxy) {
        final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final client = HttpClient()
          ..findProxy = (_) => 'PROXY 127.0.0.1:${before.mixedPort}';
        addTearDown(() async {
          if (!finishResponse.isCompleted) finishResponse.complete();
          client.close(force: true);
          await responseLines?.cancel();
          await origin.close(force: true);
        });
        origin.listen((request) async {
          request.response.bufferOutput = false;
          request.response.writeln('before removal');
          await request.response.flush();
          await finishResponse.future;
          request.response.writeln('after removal');
          await request.response.close();
        });
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${origin.port}/'),
        );
        final response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        responseLines = StreamIterator(
          response.transform(utf8.decoder).transform(const LineSplitter()),
        );
        expect(
          await responseLines.moveNext().timeout(const Duration(seconds: 5)),
          isTrue,
        );
        expect(responseLines.current, 'before removal');
      }
      final bytesBefore =
          (await controllers.single.connections())['downloadTotal'] as num;
      final ready = engine.events.firstWhere(
        (event) => event is EngineReadyEvent,
      );

      await engine.activate(
        SessionPlan(
          sessionId: 42,
          revision: 2,
          mode: RouteMode.direct,
          tun: !keepProxy,
          proxy: keepProxy,
          lan: true,
        ),
      );
      final event = await ready as EngineReadyEvent;
      final after = (await journal.load())!;
      expect(event.revision, 2);
      expect(event.effectiveProxy, keepProxy);
      expect(event.effectiveTun, !keepProxy);
      expect(event.intakeWarning, isNull);
      expect(proxy.observe().hasEnabledProxy, keepProxy);
      expect(after.tunActive, !keepProxy);
      expect(after.core?.pid, before.core?.pid);
      expect(after.mixedPort, before.mixedPort);
      expect(controllers.single.tunChanges, keepProxy ? [true, false] : [true]);
      if (responseLines != null) {
        finishResponse.complete();
        expect(
          await responseLines.moveNext().timeout(const Duration(seconds: 5)),
          isTrue,
        );
        expect(responseLines.current, 'after removal');
        expect(
          (await controllers.single.connections())['downloadTotal'],
          greaterThan(bytesBefore),
        );
      }
      expect((await engine.stop(42))?.hasPending, isFalse);
      expect(proxy.observe().hasEnabledProxy, isFalse);
      expect(await journal.load(), isNull);
    });
  }
}
