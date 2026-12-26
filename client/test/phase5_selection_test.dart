import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/server_ports.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/server_selection.dart';
import 'package:yunxian/domain/session.dart';

import 'support/fakes.dart';

Future<void> _flush() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

ServerHealth _up(String id, int ms) =>
    ServerHealth(serverId: id, reachable: true, latencyMs: ms);
ServerHealth _down(String id) => ServerHealth(serverId: id, reachable: false);

void main() {
  group('ServerSelector', () {
    final profiles = [testServer('a', label: 'A'), testServer('b', label: 'B')];

    test('手动切换始终使用首选服务器，不因故障或延迟转移', () {
      final selector = ServerSelector();
      selector.reset('a');
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.manual,
          preferredId: 'a',
          health: {'a': _down('a'), 'b': _up('b', 10)},
        ),
        'a',
      );
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.manual,
          preferredId: 'a',
          health: {'a': _down('a'), 'b': _up('b', 10)},
          exclude: {'a'},
        ),
        'b',
      );
      selector.reset('a');
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.manual,
          preferredId: 'b',
          health: {'a': _down('a'), 'b': _down('b')},
        ),
        'b',
      );
    });

    test('自动择优需要连续两轮明显更优才切换，短暂波动保持当前', () {
      final selector = ServerSelector();
      selector.reset('a');
      // 5% 差异低于阈值：保持 A。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.auto,
          preferredId: 'a',
          health: {'a': _up('a', 100), 'b': _up('b', 95)},
        ),
        'a',
      );
      // 一轮明显更优：仍保持 A，等待稳定。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.auto,
          preferredId: 'a',
          health: {'a': _up('a', 100), 'b': _up('b', 60)},
        ),
        'a',
      );
      // 回到不满足阈值：计数清零。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.auto,
          preferredId: 'a',
          health: {'a': _up('a', 100), 'b': _up('b', 90)},
        ),
        'a',
      );
      // 连续两轮 40% 更优：第二轮切换。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.auto,
          preferredId: 'a',
          health: {'a': _up('a', 100), 'b': _up('b', 60)},
        ),
        'a',
      );
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.auto,
          preferredId: 'a',
          health: {'a': _up('a', 100), 'b': _up('b', 60)},
        ),
        'b',
      );
      // 当前服务器不可用：立即选择最佳可用项。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.auto,
          preferredId: 'a',
          health: {'a': _up('a', 30), 'b': _down('b')},
        ),
        'a',
      );
    });

    test('故障转移在首选故障时立即切换，恢复后需连续两轮才切回', () {
      final selector = ServerSelector();
      selector.reset('a');
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.failover,
          preferredId: 'a',
          health: {'a': _up('a', 100), 'b': _up('b', 50)},
        ),
        'a',
      );
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.failover,
          preferredId: 'a',
          health: {'a': _down('a'), 'b': _up('b', 80)},
        ),
        'b',
      );
      // 首选仅恢复一轮：保持备用。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.failover,
          preferredId: 'a',
          health: {'a': _up('a', 70), 'b': _up('b', 80)},
        ),
        'b',
      );
      // 连续第二轮健康：切回首选。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.failover,
          preferredId: 'a',
          health: {'a': _up('a', 70), 'b': _up('b', 80)},
        ),
        'a',
      );
      // 候选全部排除时返回 null，避免无限尝试。
      expect(
        selector.choose(
          profiles: profiles,
          mode: ServerSelectionMode.failover,
          preferredId: 'a',
          health: const {},
          exclude: {'a', 'b'},
        ),
        isNull,
      );
    });
  });

  group('ServerCoordinator', () {
    test('单机不上报多机能力，自动模式也无需切换', () async {
      final catalog = MemoryServerCatalog([testServer('a')]);
      final prober = FakeServerProber();
      final container = ProviderContainer(
        overrides: [
          serverCatalogProvider.overrideWithValue(catalog),
          serverProberProvider.overrideWithValue(prober),
        ],
      );
      addTearDown(container.dispose);
      final coordinator = container.read(serverCoordinatorProvider.notifier);
      await coordinator.load();
      await _flush();
      final state = container.read(serverCoordinatorProvider);
      expect(state.multiServer, isFalse);
      expect(coordinator.supportsAutomaticSwitch, isFalse);
      expect(coordinator.chooseForNewConnection(), 'a');
      expect(coordinator.needsProbeBeforeConnect, isFalse);
    });

    test('自动择优探测两轮后切换并缓存健康与延迟', () async {
      final catalog = MemoryServerCatalog([testServer('a'), testServer('b')]);
      final prober = FakeServerProber()
        ..onProbe = (profiles, timeout) async => [
          ServerProbeResult(serverId: 'a', reachable: true, latencyMs: 90),
          ServerProbeResult(serverId: 'b', reachable: true, latencyMs: 40),
        ];
      final container = ProviderContainer(
        overrides: [
          serverCatalogProvider.overrideWithValue(catalog),
          serverProberProvider.overrideWithValue(prober),
          initialServerSelectionProvider.overrideWithValue(
            ServerSelectionMode.auto,
          ),
        ],
      );
      addTearDown(container.dispose);
      final coordinator = container.read(serverCoordinatorProvider.notifier);
      await coordinator.load();
      expect(coordinator.needsProbeBeforeConnect, isTrue);
      await coordinator.probeAll();
      var state = container.read(serverCoordinatorProvider);
      expect(state.health['a']?.latencyMs, 90);
      expect(state.health['b']?.latencyMs, 40);
      // 第一轮明显更优仍在观察期。
      expect(state.selectedId, 'a');
      expect(coordinator.chooseForNewConnection(), 'a');
      // 第二次探测连续更优后切换。
      await coordinator.probeAll();
      state = container.read(serverCoordinatorProvider);
      expect(state.selectedId, 'b');
      expect(coordinator.needsProbeBeforeConnect, isFalse);
      expect(coordinator.chooseForNewConnection(), 'b');
      expect(prober.probeCalls, 2);
    });

    test('故障记录、排除后继服务器与状态持久化回调', () async {
      final catalog = MemoryServerCatalog([
        testServer('a'),
        testServer('b'),
        testServer('c'),
      ]);
      final modes = <ServerSelectionMode>[];
      final container = ProviderContainer(
        overrides: [
          serverCatalogProvider.overrideWithValue(catalog),
          serverSelectionSaverProvider.overrideWithValue(modes.add),
        ],
      );
      addTearDown(container.dispose);
      final coordinator = container.read(serverCoordinatorProvider.notifier);
      await coordinator.load();
      coordinator.setMode(ServerSelectionMode.failover);
      expect(modes, [ServerSelectionMode.failover]);
      expect(coordinator.supportsAutomaticSwitch, isTrue);
      coordinator.reportFailure('a', detail: '出口不可用');
      final next = coordinator.selectAfterFailure(
        failedId: 'a',
        excluded: {'a'},
      );
      expect(next, 'b');
      final afterBoth = coordinator.selectAfterFailure(
        failedId: 'b',
        excluded: {'a', 'b'},
      );
      expect(afterBoth, 'c');
      expect(
        coordinator.selectAfterFailure(
          failedId: 'c',
          excluded: {'a', 'b', 'c'},
        ),
        isNull,
      );
      final state = container.read(serverCoordinatorProvider);
      expect(state.health['a']?.reachable, isFalse);
      expect(state.mode, ServerSelectionMode.failover);
    });
  });

  group('SessionController 多机选择', () {
    ProviderContainer buildContainer({
      required EventEngine engine,
      required MemoryServerCatalog catalog,
      ServerProber? prober,
      ServerSelectionMode mode = ServerSelectionMode.manual,
    }) => ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        serverCatalogProvider.overrideWithValue(catalog),
        if (prober != null) serverProberProvider.overrideWithValue(prober),
        initialServerSelectionProvider.overrideWithValue(mode),
      ],
    );

    test('自动模式连接前探测一次并选择最低延迟服务器', () async {
      final engine = EventEngine();
      final catalog = MemoryServerCatalog([testServer('a'), testServer('b')]);
      final prober = FakeServerProber()
        ..onProbe = (profiles, timeout) async => [
          ServerProbeResult(serverId: 'a', reachable: true, latencyMs: 90),
          ServerProbeResult(serverId: 'b', reachable: true, latencyMs: 40),
        ];
      final container = buildContainer(
        engine: engine,
        catalog: catalog,
        prober: prober,
        mode: ServerSelectionMode.auto,
      );
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
      });
      final session = container.read(sessionProvider.notifier);
      container.read(serverCoordinatorProvider);
      await _flush();
      expect(container.read(serverCoordinatorProvider).profiles, hasLength(2));
      session.toggle();
      expect(container.read(sessionProvider).phase, SessionPhase.connecting);
      expect(engine.plans, isEmpty);
      await _flush();
      expect(prober.probeCalls, 1);
      expect(engine.plans, hasLength(1));
      expect(engine.plans.single.serverId, 'b');
      engine.pending.single.complete();
      await _flush();
      expect(container.read(sessionProvider).phase, SessionPhase.running);
      final readyServer = container.read(serverCoordinatorProvider).selectedId;
      expect(readyServer, 'b');
    });

    test('故障转移模式连接失败后立即切换下一台服务器', () async {
      final engine = EventEngine();
      final catalog = MemoryServerCatalog([testServer('a'), testServer('b')]);
      final container = buildContainer(
        engine: engine,
        catalog: catalog,
        mode: ServerSelectionMode.failover,
      );
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
      });
      final session = container.read(sessionProvider.notifier);
      await _flush();
      session.toggle();
      await _flush();
      expect(engine.plans.single.serverId, 'a');
      engine.pending.single.completeError(
        const EngineFailure(
          '出口不可用',
          code: FailureCode.exitUnreachable,
          step: FailureStep.verifyExit,
          retryable: true,
        ),
      );
      await _flush();
      expect(engine.plans, hasLength(2));
      expect(engine.plans.last.serverId, 'b');
      expect(container.read(sessionProvider).phase, SessionPhase.reconnecting);
      expect(container.read(sessionProvider).error, contains('切换到「b」'));
      engine.pending.last.complete();
      await _flush();
      expect(container.read(sessionProvider).phase, SessionPhase.running);
      final coordinator = container.read(serverCoordinatorProvider);
      expect(coordinator.selectedId, 'b');
      expect(coordinator.health['a']?.reachable, isFalse);
    });

    test('手动切换模式不自动故障转移，失败后停在失败态', () async {
      final engine = EventEngine();
      final catalog = MemoryServerCatalog([testServer('a'), testServer('b')]);
      final container = buildContainer(engine: engine, catalog: catalog);
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
      });
      final session = container.read(sessionProvider.notifier);
      await _flush();
      session.toggle();
      await _flush();
      expect(engine.plans.single.serverId, 'a');
      engine.pending.single.completeError(
        const EngineFailure(
          '出口不可用',
          code: FailureCode.exitUnreachable,
          step: FailureStep.verifyExit,
          retryable: true,
        ),
      );
      await _flush();
      expect(engine.plans, hasLength(1));
      final state = container.read(sessionProvider);
      expect(state.phase, SessionPhase.failed);
      expect(state.error, '出口不可用');
    });

    test('自动模式首选故障且另一台可用时继续切换', () async {
      final engine = EventEngine();
      final catalog = MemoryServerCatalog([testServer('a'), testServer('b')]);
      final prober = FakeServerProber()
        ..onProbe = (profiles, timeout) async => [
          ServerProbeResult(serverId: 'a', reachable: true, latencyMs: 60),
          ServerProbeResult(serverId: 'b', reachable: true, latencyMs: 35),
        ];
      final container = buildContainer(
        engine: engine,
        catalog: catalog,
        prober: prober,
        mode: ServerSelectionMode.auto,
      );
      addTearDown(() async {
        container.dispose();
        await engine.dispose();
      });
      final session = container.read(sessionProvider.notifier);
      await _flush();
      session.toggle();
      await _flush();
      expect(engine.plans.single.serverId, 'b');
      engine.pending.single.completeError(
        const EngineFailure(
          '出口超时',
          code: FailureCode.exitTimeout,
          step: FailureStep.verifyExit,
          retryable: true,
        ),
      );
      await _flush();
      expect(engine.plans, hasLength(2));
      expect(engine.plans.last.serverId, 'a');
      engine.pending.last.complete();
      await _flush();
      expect(container.read(sessionProvider).phase, SessionPhase.running);
    });
  });
}
