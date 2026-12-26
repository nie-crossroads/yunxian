import 'dart:async';

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/application/server_ports.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/platform/windows_process.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';

ServerProfile testServer(
  String id, {
  String? label,
  String host = '192.0.2.1',
  int port = 51820,
  String? country,
}) => ServerProfile(
  id: id,
  label: label ?? id,
  endpoint: '$host:$port',
  publicKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
  deviceId: 'windows',
  keyRef: id,
  addresses: const ['10.88.77.2/32'],
  country: country,
);

class MemoryServerCatalog implements ServerCatalog {
  MemoryServerCatalog([List<ServerProfile> initial = const []])
    : profiles = [...initial];

  final List<ServerProfile> profiles;
  int loadCount = 0;
  int selectCalls = 0;

  @override
  Future<List<ServerProfile>> list() async {
    loadCount++;
    return List.of(profiles);
  }

  @override
  Future<void> select(String id) async {
    selectCalls++;
    final index = profiles.indexWhere((profile) => profile.id == id);
    if (index < 0) throw const FormatException('找不到要选择的服务器');
    profiles.insert(0, profiles.removeAt(index));
  }
}

class FakeServerProber implements ServerProber {
  @override
  Future<void> shutdown() async {}

  Future<List<ServerProbeResult>> Function(
    List<ServerProfile> profiles,
    Duration timeout,
  )?
  onProbe;
  Future<SpeedTestResult> Function(
    ServerProfile profile,
    int maxBytes,
    Duration maxDuration,
  )?
  onSpeedTest;
  int probeCalls = 0;
  int speedCalls = 0;
  final List<String> probedIds = [];

  @override
  Future<List<ServerProbeResult>> probeLatency(
    List<ServerProfile> profiles, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    probeCalls++;
    probedIds.addAll(profiles.map((profile) => profile.id));
    final handler = onProbe;
    if (handler != null) return handler(profiles, timeout);
    return [
      for (final profile in profiles)
        ServerProbeResult(serverId: profile.id, reachable: true, latencyMs: 40),
    ];
  }

  @override
  Future<SpeedTestResult> speedTest(
    ServerProfile profile, {
    int maxBytes = defaultSpeedTestMaxBytes,
    Duration maxDuration = defaultSpeedTestMaxDuration,
  }) async {
    speedCalls++;
    final handler = onSpeedTest;
    if (handler != null) return handler(profile, maxBytes, maxDuration);
    return SpeedTestResult(
      serverId: profile.id,
      ok: true,
      bytes: maxBytes,
      duration: const Duration(seconds: 1),
    );
  }
}

class MemoryRegistryStore implements RegistryStore {
  final Map<String, Map<String, RegistryValue>> keys = {};
  int notifications = 0;
  final List<String> writes = [];
  final List<String> deletes = [];

  void seed(String subKey, Map<String, RegistryValue> values) =>
      keys[subKey] = Map.of(values);

  @override
  RegistryValue? read(String subKey, String name) => keys[subKey]?[name];

  @override
  void write(String subKey, String name, RegistryValue value) {
    writes.add('$subKey::$name');
    (keys[subKey] ??= {})[name] = value;
  }

  @override
  void delete(String subKey, String name) {
    deletes.add('$subKey::$name');
    keys[subKey]?.remove(name);
  }

  @override
  void ensureKey(String subKey) => keys.putIfAbsent(subKey, () => {});

  @override
  void deleteTree(String subKey) => keys.remove(subKey);

  @override
  void notifyProxyChanged() => notifications++;
}

class FakeProcessInspector implements ProcessInspector {
  final Map<int, String> images = {};
  final List<int> terminated = [];
  bool allowTermination = true;

  @override
  Future<ProcessOwnership> ownership(int pid, String expectedPath) async {
    final actual = images[pid];
    if (actual == null) return ProcessOwnership.missing;
    return actual.toLowerCase() == expectedPath.toLowerCase()
        ? ProcessOwnership.owned
        : ProcessOwnership.foreign;
  }

  @override
  Future<bool> terminate(int pid, String expectedPath) async {
    if (await ownership(pid, expectedPath) != ProcessOwnership.owned) {
      return false;
    }
    terminated.add(pid);
    if (!allowTermination) return false;
    images.remove(pid);
    return true;
  }
}

/// Engine that lets tests control activation completion and runtime events.
class EventEngine extends NetworkEngine {
  final plans = <SessionPlan>[];
  final pending = <Completer<void>>[];
  final stops = <int>[];
  final StreamController<EngineEvent> controller =
      StreamController<EngineEvent>.broadcast();
  RecoveryReport? stopReport;
  RecoveryReport initialRecovery = const RecoveryReport.none();
  RecoveryReport retryRecoveryReport = const RecoveryReport.none();
  Future<int?> Function()? exitProbe;
  int exitProbeCalls = 0;

  @override
  Stream<EngineEvent> get events => controller.stream;

  @override
  Future<int?> probeExit() async {
    exitProbeCalls++;
    final handler = exitProbe;
    if (handler == null) return null;
    return handler();
  }

  @override
  Future<void> activate(SessionPlan plan) {
    plans.add(plan);
    final request = Completer<void>();
    pending.add(request);
    return request.future;
  }

  @override
  Future<RecoveryReport?> stop(int sessionId) async {
    stops.add(sessionId);
    return stopReport;
  }

  @override
  Future<RecoveryReport> recoverPending() async => initialRecovery;

  @override
  Future<RecoveryReport> retryRecovery() async => retryRecoveryReport;

  @override
  Future<EngineSnapshot?> inspect() async => const EngineSnapshot(
    engineName: 'Fake',
    coreVersion: 'v-test',
    coreVerified: true,
    geoVerified: true,
    dataVersion: '2026-12-18',
  );

  Future<void> dispose() => controller.close();
}
