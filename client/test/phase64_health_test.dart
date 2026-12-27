import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/system_signals.dart';
import 'package:yunxian/domain/server_selection.dart';
import 'package:yunxian/domain/session.dart';

import 'support/fakes.dart';

const _unreachable = EngineFailure(
  '测试出口不可达',
  code: FailureCode.exitUnreachable,
  step: FailureStep.verifyExit,
  retryable: true,
);

class _LiveEngine extends EventEngine implements OnlineServerEngine {
  _LiveEngine() {
    exitProbe = () async => _measure(active);
  }

  String? active;
  final latency = <String, int?>{'A': 100, 'B': 40};
  final alternatives = <String>[];
  final switches = <String>[];
  Completer<int>? pendingAlternative;
  Future<bool> Function()? onSwitch;

  int _measure(String? id) => latency[id] ?? (throw _unreachable);

  @override
  Future<void> activate(SessionPlan plan) {
    final activated = super.activate(plan);
    active = plan.serverId;
    controller.add(
      EngineReadyEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        mode: plan.mode,
        effectiveTun: plan.tun,
        effectiveProxy: plan.proxy,
        latencyMs: latency[active],
        serverLabel: active,
      ),
    );
    pending.last.complete();
    return activated;
  }

  @override
  Future<int> probeAlternative(String id, {required Duration timeout}) async {
    alternatives.add(id);
    if (pendingAlternative != null) return pendingAlternative!.future;
    return _measure(id);
  }

  @override
  Future<bool> switchServer(
    String id, {
    required int revision,
    required int latencyMs,
  }) async {
    switches.add(id);
    if (onSwitch != null && !await onSwitch!()) return false;
    active = id;
    return true;
  }
}

void main() {
  late _LiveEngine engine;
  late ProviderContainer app;
  late SessionController control;
  late WidgetTester tester;
  late StreamController<SystemSignal> signals;
  SessionState state() => app.read(sessionProvider);
  String? selected() => app.read(serverCoordinatorProvider).selectedId;

  Future<void> tick([int rounds = 1]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
  }

  void check(
    String title,
    Future<void> Function() run, {
    ServerSelectionMode mode = ServerSelectionMode.auto,
    bool single = false,
    bool reconnect = true,
  }) {
    testWidgets(title, (clock) async {
      tester = clock;
      engine = _LiveEngine();
      signals = StreamController<SystemSignal>.broadcast();
      final offline = FakeServerProber();
      final catalog = MemoryServerCatalog([
        testServer('A'),
        if (!single) testServer('B'),
      ]);
      app = ProviderContainer(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          systemSignalStreamProvider.overrideWithValue(signals.stream),
          serverCatalogProvider.overrideWithValue(catalog),
          serverProberProvider.overrideWithValue(offline),
          initialServerSelectionProvider.overrideWithValue(mode),
          initialAutoReconnectProvider.overrideWithValue(reconnect),
          serverHealthIntervalProvider.overrideWithValue(
            const Duration(seconds: 1),
          ),
        ],
      );
      control = app.read(sessionProvider.notifier);
      try {
        await tester.pump();
        control.toggle();
        await tester.pump();
        expect(state().running, isTrue);
        expect(state().serverLabel, 'A');
        final startupProbes = offline.probeCalls;
        await run();
        expect(offline.probeCalls, startupProbes, reason: '在线轮询应复用当前内核');
        expect(catalog.selectCalls, 0, reason: '临时切换不能改写首选服务器');
      } finally {
        await control.shutdown();
        app.dispose();
        await signals.close();
        await engine.dispose();
        await tester.pump();
      }
    });
  }

  check('自动择优同时满足两项阈值才计入连续轮次，临界值和中途波动', () async {
    engine.latency['B'] = 81; // 19 ms faster but only 19%.
    await tick(2);
    engine.latency.addAll({'A': 50, 'B': 36}); // 28% faster but only 14 ms.
    await tick(2);
    engine.latency.addAll({'A': 75, 'B': 60}); // Both exact thresholds.
    await tick();
    engine.latency['B'] = 61;
    await tick();
    engine.latency['B'] = 60;
    await tick();
    expect(engine.switches, isEmpty);
    expect(selected(), 'A');
    await tick();
    expect(engine.switches, ['B']);
    expect(selected(), 'B');
    expect(state().serverLabel, 'B');
    expect(state().latencyMs, 60);
    expect(engine.plans, hasLength(1));
  });

  check('切换未获确认且旧出口仍然可用，保持旧选择和当前会话', () async {
    final ready = Completer<bool>();
    engine.onSwitch = () => ready.future;
    await tick(2);
    expect(engine.switches, ['B']);
    expect(selected(), 'A');
    expect(state().serverLabel, 'A');
    ready.complete(false);
    await tester.pump();
    expect(state().running, isTrue);
    expect(state().serverLabel, 'A');
    expect(selected(), 'A');
    expect(engine.stops, isEmpty);
  });

  check('切换后出口无法确认，停止接入并按偏好报告失败', () async {
    engine.onSwitch = () async => throw _unreachable;
    await tick(2);
    expect(engine.switches, ['B']);
    expect(engine.stops, hasLength(1));
    expect(state().phase, SessionPhase.failed);
    expect(state().failure, isNotNull);
    expect(selected(), 'A');
  }, reconnect: false);

  check(
    '已确认旧出口失联，切换被拒后不能继续显示已连接',
    () async {
      engine.latency['A'] = null;
      engine.onSwitch = () async => false;
      await tick(2);
      expect(engine.switches, ['B']);
      expect(state().phase, SessionPhase.failed);
      expect(state().failure?.code, FailureCode.exitUnreachable);
    },
    mode: ServerSelectionMode.failover,
    reconnect: false,
  );

  check('本机入口异常立即停止，不能通过更换远端服务器掩盖', () async {
    final slow = engine.pendingAlternative = Completer<int>();
    engine.exitProbe = () async => throw const EngineFailure(
      '代理入口已失效',
      code: FailureCode.systemProxyFailed,
      step: FailureStep.running,
    );
    await tick();
    expect(engine.switches, isEmpty);
    expect(engine.stops, hasLength(1));
    expect(state().phase, SessionPhase.failed);
    expect(state().failure?.code, FailureCode.systemProxyFailed);
    slow.complete(10);
    await tester.pump();
    expect(engine.switches, isEmpty);
  }, reconnect: false);

  for (final single in [true, false]) {
    check(
      single ? '单机仅检查当前出口' : '手动模式不检查或切换备用服务器',
      () async {
        engine.latency['A'] = 165;
        await tick(2);
        expect(engine.exitProbeCalls, 2);
        expect(state().latencyMs, 165);
        expect(engine.alternatives, isEmpty);
        expect(engine.switches, isEmpty);
        expect(selected(), 'A');
      },
      single: single,
      mode: single ? ServerSelectionMode.auto : ServerSelectionMode.manual,
    );
  }

  for (final reconnect in [true, false]) {
    check(
      '两轮无可用出口，按自动重连开关处理（$reconnect）',
      () async {
        engine.latency.clear();
        await tick();
        expect(state().running, isTrue);
        expect(engine.stops, isEmpty);
        await tick();
        expect(engine.switches, isEmpty);
        expect(engine.stops, hasLength(1));
        if (reconnect) {
          expect(state().phase, SessionPhase.reconnecting);
          expect(state().reconnectAttempt, 1);
          engine.latency['A'] = 80;
          await tick();
          expect(engine.plans, hasLength(2));
          expect(engine.plans.last.sessionId, engine.plans.first.sessionId);
          expect(state().running, isTrue);
          expect(state().reconnectAttempt, 0);
        } else {
          expect(state().phase, SessionPhase.failed);
          await tick(3);
          expect(engine.plans, hasLength(1));
        }
      },
      reconnect: reconnect,
      mode: ServerSelectionMode.failover,
    );
  }

  check('故障与恢复交替时，两次连续失败才切走，两次连续成功才切回', () async {
    engine.latency['A'] = null;
    await tick();
    engine.latency['A'] = 100;
    await tick();
    engine.latency['A'] = null;
    await tick();
    expect(engine.switches, isEmpty);
    await tick();
    expect(selected(), 'B');
    engine.latency['A'] = 100;
    await tick();
    engine.latency['A'] = null;
    await tick();
    engine.latency['A'] = 100;
    await tick();
    expect(engine.switches, ['B']);
    await tick();
    expect(engine.switches, ['B', 'A']);
    expect(selected(), 'A');
    expect(engine.stops, isEmpty);
  }, mode: ServerSelectionMode.failover);

  check('慢探测期间不重叠，结束后等待完整间隔再探测', () async {
    final pending = Completer<int?>();
    engine.exitProbe = () => pending.future;
    await tick(3);
    expect(engine.exitProbeCalls, 1);
    pending.complete(100);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 999));
    expect(engine.exitProbeCalls, 1);
    await tester.pump(const Duration(milliseconds: 1));
    expect(engine.exitProbeCalls, 2);
  });

  check('网络变化丢弃未完成的一轮并合并复核，不能用旧网络的延迟触发切换', () async {
    await tick();
    final pending = engine.pendingAlternative = Completer<int>();
    await tick();
    signals.add(const SystemSignal(SystemSignalKind.networkChanged));
    signals.add(const SystemSignal(SystemSignalKind.resumed));
    await tester.pump();
    expect(engine.exitProbeCalls, 2);
    engine.pendingAlternative = null;
    pending.complete(10);
    await tester.pump();
    expect(engine.exitProbeCalls, 3);
    expect(engine.switches, isEmpty);
    await tick();
    expect(engine.switches, ['B']);
  });

  check('切换确认时收到唤醒，先发布内核已选的新出口，再复核新出口', () async {
    final pending = Completer<bool>();
    engine.onSwitch = () => pending.future;
    await tick(2);
    signals.add(const SystemSignal(SystemSignalKind.resumed));
    await tester.pump();
    expect(selected(), 'A');
    pending.complete(true);
    await tester.pump();
    expect(selected(), 'B');
    expect(state().latencyMs, 40);
    expect(engine.alternatives, ['B', 'B', 'A']);
    expect(engine.plans, hasLength(1));
  });

  check('探测中收到模拟离线信号，恢复前停止检查且不采纳迟到成功', () async {
    final pending = engine.pendingAlternative = Completer<int>();
    await tick();
    signals.add(const SystemSignal(SystemSignalKind.offline));
    await tester.pump();
    pending.complete(10);
    await tick(3);
    expect(engine.exitProbeCalls, 1);
    expect(engine.switches, isEmpty);
    expect(state().phase, SessionPhase.reconnecting);
    signals.add(const SystemSignal(SystemSignalKind.online));
    await tester.pump();
    expect(state().running, isTrue);
    await tick();
    expect(engine.exitProbeCalls, 2);
    expect(engine.switches, isEmpty);
  });

  check('停止后迟到的出口异常不会重连或再次调度', () async {
    final pending = Completer<int?>();
    engine.exitProbe = () => pending.future;
    await tick();
    expect(engine.exitProbeCalls, 1);
    await control.stop();
    pending.completeError(_unreachable);
    await tick(4);
    expect(engine.exitProbeCalls, 1);
    expect(engine.plans, hasLength(1));
    expect(state().phase, SessionPhase.idle);
  });

  check('手动停止优先于正在确认的切换结果', () async {
    final ready = Completer<bool>();
    engine.onSwitch = () => ready.future;
    await tick(2);
    expect(engine.switches, ['B']);
    await control.stop();
    ready.complete(true);
    await tick(3);
    expect(selected(), 'A');
    expect(state().phase, SessionPhase.idle);
    expect(engine.plans, hasLength(1));
  });

  check('改为直连后放弃上一轮候选探测，不再检查服务器', () async {
    await tick();
    final pending = Completer<int>();
    engine.pendingAlternative = pending;
    await tick();
    expect(engine.alternatives, ['B', 'B']);
    control.select(mode: RouteMode.direct);
    await tester.pump();
    pending.complete(30);
    await tick(3);
    expect(engine.exitProbeCalls, 2);
    expect(engine.switches, isEmpty);
    expect(state().effectiveMode, RouteMode.direct);
    expect(state().serverLabel, isNull);
    expect(state().running, isTrue);
  });
}
