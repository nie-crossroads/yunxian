import 'dart:async';

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/platform/windows_process.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';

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

  @override
  Stream<EngineEvent> get events => controller.stream;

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
