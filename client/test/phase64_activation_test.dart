import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/routing.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/control_client.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_config.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_process.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'support/fakes.dart';

// A loopback listener stands in for the mixed port. No executable is started,
// system settings are in memory and the health URL never leaves the fake.
class _Locator extends CoreLocator {
  _Locator(super.paths);

  @override
  Future<CoreVerification> prepareHome() async => CoreVerification(
    manifest: loadManifest(),
    binaryOk: true,
    binaryDetail: null,
    versionOutput: null,
    versionOk: true,
    geo: const [],
  );
}

class _Keys extends FileDeviceKeyStore {
  _Keys({required super.directory});

  @override
  Future<Uint8List> resolve(String keyRef) async => Uint8List(32);
}

class _Handle implements CoreProcessHandle {
  _Handle(this.socket, this.pid) {
    socket.listen((peer) => peer.destroy());
  }

  final ServerSocket socket;
  final _exited = Completer<int>();

  @override
  final int pid;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  List<String> get recentOutput => ['synthetic kernel $pid'];

  @override
  Future<int> get exitCode => _exited.future;

  @override
  void kill() {
    if (!_exited.isCompleted) _exited.complete(socket.close().then((_) => 1));
  }
}

class _Launcher implements CoreProcessLauncher {
  final handles = <_Handle>[];
  final pairs = <Set<int>>[];
  String redacted = '';

  @override
  Future<CoreProcessHandle> start({
    required String executable,
    required List<String> arguments,
    required String workingDirectory,
  }) async {
    final config = await File(arguments.last).readAsString();
    redacted = redactMihomoConfig(config);
    int port(String prefix) =>
        int.parse(RegExp('$prefix([0-9]+)').firstMatch(config)![1]!);
    final mixed = port('mixed-port: ');
    final controller = port('external-controller: 127.0.0.1:');
    pairs.add({mixed, controller});
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, mixed);
    final handle = _Handle(socket, 101 + handles.length);
    handles.add(handle);
    return handle;
  }
}

class _Control extends ControlClient {
  _Control(this.launcher, this.versionName, this.measure, int port)
    : super(port: port, secret: 'test');

  final _Launcher launcher;
  final String versionName;
  final Future<int> Function(Duration) measure;
  String? actual = firstOnlineMember;
  bool loseReply = false;
  Uri? lastProbe;

  @override
  Future<Map<String, dynamic>> version() async => {'version': versionName};

  @override
  Future<Map<String, dynamic>> configs() async => {
    'mixed-port': launcher.pairs.last.first,
    'mode': 'rule',
  };

  @override
  Future<Map<String, dynamic>> proxies() async => {
    'proxies': {
      proxyOutbound: {'now': actual},
    },
  };

  @override
  Future<void> selectMember(String group, String member) async {
    expect(group, proxyOutbound);
    expect(member, 'YX-ROUTE-2');
    if (loseReply) throw TimeoutException('lost reply');
  }

  @override
  Future<String?> selectedMember(String group) async => actual;

  @override
  Future<Map<String, dynamic>> connections() async => {};

  @override
  Future<int> proxyDelay(
    String name, {
    required Uri url,
    Duration timeout = const Duration(seconds: 5),
  }) {
    lastProbe = url;
    return measure(timeout);
  }
}

void main() {
  const plan = SessionPlan(
    sessionId: 1,
    revision: 1,
    mode: RouteMode.global,
    tun: false,
    proxy: true,
    lan: true,
  );
  late _Launcher launcher;
  late MemoryRegistryStore registry;
  late WindowsNetworkEngine engine;
  late _Control control;
  late List<Duration> budgets;
  late List<EngineEvent> events;
  late Future<int> Function() measure;

  Future<void> prepare({
    Duration timeout = const Duration(seconds: 15),
    Future<int> Function()? allocate,
  }) async {
    final root = await Directory.systemTemp.createTemp('yunxian-activation-');
    final paths = AppPaths(root: root, coreDir: Directory('assets/core'));
    final locator = _Locator(paths);
    final version = locator.loadManifest()!.version;
    launcher = _Launcher();
    registry = MemoryRegistryStore();
    budgets = [];
    events = [];
    measure = () async => 45;
    engine = WindowsNetworkEngine(
      paths: paths,
      locator: locator,
      launcher: launcher,
      proxy: SystemProxyAdapter(registry),
      keyStore: _Keys(directory: paths.keysDir),
      exitProbeTimeout: timeout,
      portAllocator: allocate,
      clientFactory: (port, _) =>
          control = _Control(launcher, version, (budget) {
            budgets.add(budget);
            return measure();
          }, port),
    );
    final listener = engine.events.listen(events.add);
    addTearDown(() async {
      await listener.cancel();
      await engine.stop(plan.sessionId);
      await root.delete(recursive: true);
    });
    await engine.servers.save(testServer('fake'));
  }

  Matcher failed(FailureCode code) =>
      throwsA(isA<EngineFailure>().having((e) => e.code, 'code', code));

  Future<void> startGroup() async {
    await prepare();
    await engine.servers.save(testServer('duplicate'));
    await engine.servers.save(
      ServerProfile.fromJson({
        ...testServer('invalid').toJson(),
        'publicKey': 'BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'allowedRoutes': ['192.0.2.0/64'],
      }),
    );
    await engine.servers.save(
      ServerProfile.fromJson({
        ...testServer('next').toJson(),
        'publicKey': 'AgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'healthCheckUrl': 'http://192.0.2.2/backup',
      }),
    );
    await engine.activate(
      const SessionPlan(
        sessionId: 1,
        revision: 1,
        mode: RouteMode.rule,
        tun: false,
        proxy: true,
        lan: true,
        serverId: 'fake',
        automaticSelection: true,
      ),
    );
  }

  test('损坏和重复备用项不影响主出口，规则保持指向选择组，所有密钥都脱敏', () async {
    await startGroup();
    expect(launcher.redacted, contains('type: select'));
    expect(launcher.redacted, contains('MATCH,$proxyOutbound'));
    expect(launcher.redacted, isNot(contains('YX-ROUTE-3')));
    expect(
      'private-key: "<redacted>"'.allMatches(launcher.redacted),
      hasLength(2),
    );
    for (final id in ['duplicate', 'invalid']) {
      await expectLater(
        engine.probeAlternative(id, timeout: const Duration(seconds: 1)),
        failed(FailureCode.configInvalid),
      );
    }
    await engine.probeAlternative('next', timeout: const Duration(seconds: 1));
    expect(control.lastProbe?.path, '/backup');
  });

  test('以读回为准，保留原出口或在切换响应丢失后识别新出口', () async {
    await startGroup();
    expect(
      await engine.switchServer('next', revision: 1, latencyMs: 30),
      isFalse,
    );
    await engine.probeExit();
    expect(control.lastProbe?.path, isNot('/backup'));
    control.loseReply = true;
    control.actual = 'YX-ROUTE-2';
    expect(
      await engine.switchServer('next', revision: 1, latencyMs: 30),
      isTrue,
    );
    await engine.probeExit();
    expect(control.lastProbe?.path, '/backup');
    expect(events.whereType<EngineReadyEvent>(), hasLength(1));
    expect(launcher.handles, hasLength(1));
  });

  test('切换后读不到选择时禁止复用未确认的内核', () async {
    await startGroup();
    control.actual = null;
    await expectLater(
      engine.switchServer('next', revision: 1, latencyMs: 30),
      failed(FailureCode.exitUnreachable),
    );
    await engine.activate(
      const SessionPlan(
        sessionId: 1,
        revision: 2,
        mode: RouteMode.rule,
        tun: false,
        proxy: true,
        lan: true,
        serverId: 'fake',
        automaticSelection: true,
      ),
    );
    expect(launcher.handles, hasLength(2));
  });

  test('首次出口异常后在同一内核重试一次，成功后才接管，诊断不保留响应正文', () async {
    await prepare();
    measure = () async {
      expect(registry.writes, isEmpty);
      if (budgets.length == 1) {
        throw const ControlApiException(503, 'synthetic-sensitive-body');
      }
      return 56;
    };
    await engine.activate(plan);
    await Future<void>.delayed(Duration.zero);
    expect(launcher.handles, hasLength(1));
    expect(budgets, hasLength(2));
    expect(budgets.first, lessThanOrEqualTo(const Duration(seconds: 10)));
    expect(budgets.last, lessThan(const Duration(seconds: 15)));
    expect(events.whereType<EngineReadyEvent>().single.latencyMs, 56);
    final probes = events.whereType<EngineProbeEvent>().toList();
    expect(probes.map((p) => p.attempt), [1, 2]);
    expect(probes.first.status, 503);
    expect(probes.first.failure, FailureCode.exitUnreachable);
    expect(probes.last.failure, isNull);
    expect(probes.last.elapsedMs, greaterThanOrEqualTo(probes.first.elapsedMs));
    final log = engine.diagnosticsLog.join(' ');
    expect(log, contains('source=api_503 retry=true'));
    expect(log, contains('attempt=2'));
    expect(log, isNot(contains('synthetic-sensitive-body')));
  });

  test('持续超时只尝试两次，保留超时分类及控制状态码，清理所有入口', () async {
    await prepare();
    measure = () async => throw const ControlApiException(504, 'secret');
    await expectLater(
      engine.activate(plan),
      throwsA(
        isA<EngineFailure>()
            .having((e) => e.code, 'code', FailureCode.exitTimeout)
            .having(
              (e) => (e.cause as ControlApiException).statusCode,
              'status',
              504,
            )
            .having(
              (e) => e.cause.toString(),
              'cause',
              isNot(contains('secret')),
            ),
      ),
    );
    expect(budgets, hasLength(2));
    expect(events.whereType<EngineReadyEvent>(), isEmpty);
    expect(registry.writes, isEmpty);
    expect(engine.paths.journalFile.existsSync(), isFalse);
    expect(engine.paths.runtimeDir.listSync(), isEmpty);
  });

  for (final (error, code) in <(Object, FailureCode)>[
    (const ControlApiException(401, 'denied'), FailureCode.permissionDenied),
    (const ControlApiException(400, 'bad probe'), FailureCode.configInvalid),
    (
      const SocketException('offline', osError: OSError('offline', 10050)),
      FailureCode.networkLost,
    ),
  ]) {
    test('明确失败 ${code.id} 不进行出口重试', () async {
      await prepare();
      measure = () async => throw error;
      await expectLater(engine.activate(plan), failed(code));
      expect(budgets, hasLength(1));
      expect(registry.writes, isEmpty);
    });
  }

  test('控制通道无响应也受总预算约束，超时后忽略迟到成功', () async {
    await prepare(timeout: const Duration(milliseconds: 300));
    final delayed = Completer<int>();
    measure = () => delayed.future;
    await expectLater(
      engine.activate(plan).timeout(const Duration(seconds: 4)),
      failed(FailureCode.exitTimeout),
    );
    delayed.complete(1);
    await Future<void>.delayed(Duration.zero);
    expect(budgets, hasLength(1));
    expect(events.whereType<EngineReadyEvent>(), isEmpty);
    expect(registry.writes, isEmpty);
  });

  test('取消在途重试不等待剩余预算，也不会发布迟到成功', () async {
    await prepare();
    final retry = Completer<void>();
    final delayed = Completer<int>();
    measure = () async {
      if (budgets.length == 1) throw TimeoutException('temporary');
      retry.complete();
      return delayed.future;
    };
    final result = expectLater(
      engine.activate(plan),
      failed(FailureCode.cancelled),
    );
    await retry.future.timeout(const Duration(seconds: 5));
    await engine.stop(plan.sessionId).timeout(const Duration(seconds: 2));
    await result;
    delayed.complete(1);
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<EngineReadyEvent>(), isEmpty);
    expect(registry.writes, isEmpty);
    expect(engine.paths.journalFile.existsSync(), isFalse);
  });

  test('同一会话的入口和控制端口不同，新内核不沿用上一对端口或日志', () async {
    await prepare();
    await engine.activate(plan);
    await engine.stop(plan.sessionId);
    await engine.activate(plan);
    expect(launcher.pairs, hasLength(2));
    expect(launcher.pairs.expand((pair) => pair).toSet(), hasLength(4));
    expect(engine.diagnosticsLog, contains('synthetic kernel 102'));
    expect(engine.diagnosticsLog, isNot(contains('synthetic kernel 101')));
  });

  test('端口分配器反复返回同一端口时有界失败，未启动内核', () async {
    var calls = 0;
    await prepare(
      allocate: () async {
        calls++;
        return 12345;
      },
    );
    await expectLater(engine.activate(plan), failed(FailureCode.portConflict));
    expect(calls, inInclusiveRange(2, 8));
    expect(launcher.handles, isEmpty);
    expect(registry.writes, isEmpty);
    expect(engine.paths.journalFile.existsSync(), isFalse);
  });
}
