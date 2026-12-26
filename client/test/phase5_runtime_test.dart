import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/system_signals.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_config.dart';
import 'package:yunxian/infrastructure/mihomo/server_prober.dart';
import 'package:yunxian/infrastructure/platform/auto_start.dart';
import 'package:yunxian/infrastructure/platform/system_monitor.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/mihomo/control_client.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'support/fakes.dart';

Future<void> _flush() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  group('开机启动注册表项', () {
    test('启用写入当前用户 Run 项并带 --autostart，禁用只删除本项目项', () {
      final registry = MemoryRegistryStore()
        ..seed(windowsRunKey, {
          'OtherApp': const RegistryValue.string('"C:\\Other\\app.exe"'),
        });
      final registration = AutoStartRegistration(
        registry: registry,
        executablePath: r'C:\Program Files\Yunxian\yunxian.exe',
      );
      registry.write(
        windowsRunKey,
        yunxianAutoStartValue,
        const RegistryValue.string('obsolete.exe --autostart'),
      );
      expect(registration.isEnabled, isFalse);
      expect(
        registration.command,
        r'"C:\Program Files\Yunxian\yunxian.exe" --autostart',
      );

      expect(registration.setEnabled(true), isTrue);
      expect(registration.isEnabled, isTrue);
      expect(
        registry.read(windowsRunKey, yunxianAutoStartValue),
        const RegistryValue.string(
          r'"C:\Program Files\Yunxian\yunxian.exe" --autostart',
        ),
      );
      expect(
        registry.read(windowsRunKey, 'OtherApp'),
        const RegistryValue.string('"C:\\Other\\app.exe"'),
      );

      expect(registration.setEnabled(false), isTrue);
      expect(registration.isEnabled, isFalse);
      expect(registry.read(windowsRunKey, yunxianAutoStartValue), isNull);
      expect(registry.read(windowsRunKey, 'OtherApp'), isNotNull);
    });

    test('真实 Windows 注册表适配器可写入、读取并清理独立测试键', () {
      if (!Platform.isWindows) return;
      final registry = WindowsRegistryStore();
      final key = 'Software\\YunxianAcceptanceTest$pid';
      try {
        registry.ensureKey(key);
        registry.write(
          key,
          'Startup',
          const RegistryValue.string(r'"C://Apps//yunxian.exe" --autostart'),
        );
        final value = registry.read(key, 'Startup');
        expect(value?.type, RegistryValue.regSz);
        expect(value?.value, r'"C://Apps//yunxian.exe" --autostart');
        registry.delete(key, 'Startup');
        expect(registry.read(key, 'Startup'), isNull);
      } finally {
        registry.deleteTree(key);
      }
    });

    test('路径中的引号被去除，重复启用保持同一命令', () {
      final registry = MemoryRegistryStore();
      final registration = AutoStartRegistration(
        registry: registry,
        executablePath: '"C:\\Apps\\yunxian.exe"',
      );
      expect(registration.command, r'"C:\Apps\yunxian.exe" --autostart');
      expect(registration.setEnabled(true), isTrue);
      expect(registration.setEnabled(true), isTrue);
      expect(
        registry.keys[windowsRunKey]!.keys,
        contains(yunxianAutoStartValue),
      );
    });
  });

  group('SystemMonitor 系统事件', () {
    test('首次采样只建立基线，之后识别断网、恢复、切网与唤醒', () async {
      var now = DateTime(2026, 1, 1, 12);
      var sample = const SystemProbeSample(
        online: true,
        fingerprint: 'eth0:192.0.2.10',
      );
      var fail = false;
      final monitor = SystemMonitor(
        probe: () async {
          if (fail) throw StateError('probe failed');
          return sample;
        },
        now: () => now,
        interval: const Duration(milliseconds: 20),
      );
      final kinds = <SystemSignalKind>[];
      final subscription = monitor.signals.listen(
        (signal) => kinds.add(signal.kind),
      );
      addTearDown(() async {
        await subscription.cancel();
        monitor.dispose();
      });
      Future<void> step() async {
        await monitor.check();
        await _flush();
      }

      await step();
      expect(kinds, isEmpty);

      // 同一网络持续在线不发信号。
      now = now.add(const Duration(seconds: 3));
      await step();
      expect(kinds, isEmpty);

      sample = const SystemProbeSample(online: false, fingerprint: '');
      now = now.add(const Duration(seconds: 3));
      await step();
      expect(kinds, [SystemSignalKind.offline]);

      sample = const SystemProbeSample(
        online: true,
        fingerprint: 'eth0:192.0.2.10',
      );
      await step();
      expect(kinds, [SystemSignalKind.offline, SystemSignalKind.online]);

      sample = const SystemProbeSample(
        online: true,
        fingerprint: 'wlan0:192.0.2.20',
      );
      await step();
      expect(kinds.last, SystemSignalKind.networkChanged);

      // 时钟跳变超过阈值视为从休眠恢复，指纹不变也发送 resumed。
      now = now.add(const Duration(seconds: 30));
      await step();
      expect(kinds.last, SystemSignalKind.resumed);

      // 在离线前探测异常只发送一次 offline。
      fail = true;
      await step();
      expect(kinds.last, SystemSignalKind.offline);
      final offlineCount = kinds
          .where((kind) => kind == SystemSignalKind.offline)
          .length;
      await step();
      expect(
        kinds.where((kind) => kind == SystemSignalKind.offline).length,
        offlineCount,
      );
    });

    test('dispose 后不再发送信号', () async {
      var sample = const SystemProbeSample(
        online: true,
        fingerprint: 'eth0:192.0.2.10',
      );
      final monitor = SystemMonitor(
        probe: () async => sample,
        interval: const Duration(milliseconds: 10),
      );
      final kinds = <SystemSignalKind>[];
      final subscription = monitor.signals.listen(
        (signal) => kinds.add(signal.kind),
      );
      addTearDown(subscription.cancel);
      await monitor.check();
      sample = const SystemProbeSample(online: false, fingerprint: '');
      monitor.dispose();
      await monitor.check();
      await _flush();
      expect(kinds, isEmpty);
    });
  });

  group('探测内核配置与限量读取', () {
    test('探针配置只监听回环、不使用 TUN，并包含受密钥保护的入口', () {
      final profile = testServer('a', label: 'A');
      final config = buildProbeConfig(
        entries: [
          ProbeProxyEntry(
            name: 'YX-PROBE-1',
            server: profile,
            privateKeyBase64: 'private-key-value',
          ),
        ],
        mixedPort: 18080,
        controllerPort: 18081,
        controllerSecret: 'secret-token',
      );
      expect(config, contains('mixed-port: 18080'));
      expect(config, contains('allow-lan: false'));
      expect(config, contains('bind-address: 127.0.0.1'));
      expect(config, contains('external-controller: 127.0.0.1:18081'));
      expect(config, contains('secret: "secret-token"'));
      expect(config, contains('find-process-mode: off'));
      expect(config, contains('tun:\n  enable: false'));
      expect(config, isNot(contains('proxy-groups')));
      expect(config, contains('- name: "YX-PROBE-1"'));
      expect(config, contains('type: wireguard'));
      expect(config, contains('private-key: "private-key-value"'));
      expect(config, contains('remote-dns-resolve: false'));
      expect(config, contains('"MATCH,YX-PROBE-1"'));
      final redacted = redactMihomoConfig(config);
      expect(redacted, isNot(contains('private-key-value')));
      expect(redacted, isNot(contains('secret-token')));
      expect(redacted, contains('"<redacted>"'));
    });

    test('探针配置拒绝空入口、无效端口与空密钥', () {
      final profile = testServer('a');
      final entry = ProbeProxyEntry(
        name: 'YX-PROBE-1',
        server: profile,
        privateKeyBase64: 'key',
      );
      expect(
        () => buildProbeConfig(
          entries: const [],
          mixedPort: 18080,
          controllerPort: 18081,
          controllerSecret: 'secret',
        ),
        throwsArgumentError,
      );
      expect(
        () => buildProbeConfig(
          entries: [entry],
          mixedPort: 18080,
          controllerPort: 18080,
          controllerSecret: 'secret',
        ),
        throwsArgumentError,
      );
      expect(
        () => buildProbeConfig(
          entries: [entry],
          mixedPort: 0,
          controllerPort: 18081,
          controllerSecret: 'secret',
        ),
        throwsArgumentError,
      );
      expect(
        () => buildProbeConfig(
          entries: [entry],
          mixedPort: 18080,
          controllerPort: 18081,
          controllerSecret: '',
        ),
        throwsArgumentError,
      );
    });

    test('readLimitedBytes 在达到字节上限后停止读取', () async {
      final controller = StreamController<List<int>>();
      addTearDown(controller.close);
      final future = readLimitedBytes(
        controller.stream,
        maxBytes: 100,
        maxDuration: const Duration(seconds: 5),
      );
      for (var i = 0; i < 10; i++) {
        controller.add(List<int>.filled(70, 1));
      }
      expect(await future, 100);
    });

    test('readLimitedBytes 在达到时长上限后返回已读取字节', () async {
      final stream = Stream<List<int>>.periodic(
        const Duration(milliseconds: 10),
        (_) => List<int>.filled(10, 1),
      );
      final bytes = await readLimitedBytes(
        stream,
        maxBytes: 1024 * 1024,
        maxDuration: const Duration(milliseconds: 55),
      );
      expect(bytes, greaterThan(0));
      expect(bytes, lessThan(1024 * 1024));
    });
  });

  group('出口复核', () {
    test('未运行或未启动引擎时 probeExit 返回 null', () async {
      final root = Directory.systemTemp.createTempSync('yunxian-probe-exit-');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final engine = WindowsNetworkEngine(
        paths: AppPaths(root: root, coreDir: Directory('assets/core')),
      );
      expect(await engine.probeExit(), isNull);
      final failure = classifyExitProbeError(
        const ControlApiException(408, 'timeout'),
      );
      expect(failure.code, FailureCode.exitTimeout);
      expect(failure.retryable, isTrue);
      expect(failure.step, FailureStep.verifyExit);
      expect(
        classifyExitProbeError(const ControlApiException(503, 'unavailable'))
            .code,
        FailureCode.exitUnreachable,
      );
      expect(
        classifyExitProbeError(TimeoutException('slow')).code,
        FailureCode.exitTimeout,
      );
    });
  });

  group('服务器探针', () {
    test('内核不可用时直接返回不可达而不留下临时文件', () async {
      final root = Directory.systemTemp.createTempSync('yunxian-prober-');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final paths = AppPaths(root: root, coreDir: Directory('missing-core'));
      final prober = MihomoServerProber(paths: paths);
      final results = await prober.probeLatency([
        testServer('a'),
        testServer('b'),
      ]);
      expect(results, hasLength(2));
      expect(results.every((result) => !result.reachable), isTrue);
      expect(results.first.detail, isNotEmpty);
      expect(
        paths.runtimeDir.existsSync()
            ? paths.runtimeDir
                  .listSync()
                  .where((entity) => entity.path.endsWith('.yaml'))
                  .toList()
            : const [],
        isEmpty,
      );
    });

    test('真实内核：不可达的 WireGuard 出口返回不可用并清理临时配置', () async {
      final coreDir = _coreDir();
      final root = Directory.systemTemp.createTempSync('yunxian-prober-live-');
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      final paths = AppPaths(root: root, coreDir: coreDir);
      final store = FileDeviceKeyStore(directory: paths.keysDir);
      final created = await store.create('probe-device');
      final profile = ServerProfile(
        id: 'unreachable-server',
        label: '不可达测试服务器',
        endpoint: '192.0.2.1:51820',
        publicKey: testServer('key').publicKey,
        deviceId: 'probe-device',
        keyRef: created.keyRef,
        addresses: const ['10.88.77.2/32'],
        allowedRoutes: const ['0.0.0.0/0'],
      );
      final prober = MihomoServerProber(
        paths: paths,
        keyStore: store,
        startupTimeout: const Duration(seconds: 15),
      );
      final results = await prober.probeLatency([
        profile,
      ], timeout: const Duration(seconds: 1));
      expect(results, hasLength(1));
      expect(results.single.reachable, isFalse);
      expect(results.single.detail, isNotEmpty);
      expect(
        paths.runtimeDir.listSync().where(
          (entity) => entity.path.contains('probe-'),
        ),
        isEmpty,
      );
      // Direct access to the local HTTP server must not bypass WireGuard.
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => local.close(force: true));
      var hits = 0;
      local.listen((request) {
        hits++;
        request.response.write('direct');
        unawaited(request.response.close());
      });
      final speed = await MihomoServerProber(
        paths: paths,
        keyStore: store,
        speedTestUrl: 'http://127.0.0.1:${local.port}/',
      ).speedTest(profile, maxDuration: const Duration(seconds: 1));
      expect(hits, 0);
      expect(speed.ok, isFalse);
      // 设备密钥无效时无需启动内核即可返回失败。
      final invalid = await prober.speedTest(
        ServerProfile.fromJson({...profile.toJson(), 'keyRef': 'missing-key'}),
      );
      expect(invalid.ok, isFalse);
      expect(invalid.detail, isNotEmpty);
      expect(invalid.bytes, 0);
      expect(
        paths.runtimeDir.listSync().where(
          (entity) => entity.path.contains('probe-'),
        ),
        isEmpty,
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}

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
