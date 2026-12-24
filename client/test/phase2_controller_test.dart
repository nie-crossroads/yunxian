import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/session.dart';

import 'support/fakes.dart';

RecoveryReport _pendingReport() => RecoveryReport(
  items: const [
    RecoveryItemReport(
      kind: RecoveryItemKind.proxyEnable,
      state: RecoveryItemState.failed,
      detail: '系统错误 5',
    ),
  ],
  time: DateTime.utc(2026, 12, 18),
  hadJournal: true,
);

RecoveryReport _restoredReport() => RecoveryReport(
  items: const [
    RecoveryItemReport(
      kind: RecoveryItemKind.proxyEnable,
      state: RecoveryItemState.restored,
    ),
  ],
  time: DateTime.utc(2026, 12, 18),
  hadJournal: true,
  coreStopped: true,
);

Future<void> _flush() => Future<void>.delayed(const Duration(milliseconds: 5));

void main() {
  late EventEngine engine;
  late ProviderContainer container;
  late SessionController controller;

  setUp(() {
    engine = EventEngine();
    container = ProviderContainer(
      overrides: [networkEngineProvider.overrideWithValue(engine)],
    );
    controller = container.read(sessionProvider.notifier);
  });

  tearDown(() async {
    container.dispose();
    await engine.dispose();
  });

  test('启动时读取引擎诊断并恢复遗留系统设置', () async {
    engine.initialRecovery = _restoredReport();
    final boot = ProviderContainer(
      overrides: [networkEngineProvider.overrideWithValue(engine)],
    );
    addTearDown(boot.dispose);
    boot.read(sessionProvider);
    await _flush();
    await _flush();
    final state = boot.read(sessionProvider);
    expect(state.engine?.ready, isTrue);
    expect(state.engine?.coreVersion, 'v-test');
    expect(state.recovery?.recoveredSomething, isTrue);
    expect(state.phase, SessionPhase.idle);
  });

  test('启动时恢复未完成则进入可重试恢复状态，重试成功后归零', () async {
    engine.initialRecovery = _pendingReport();
    engine.retryRecoveryReport = _restoredReport();
    final boot = ProviderContainer(
      overrides: [networkEngineProvider.overrideWithValue(engine)],
    );
    addTearDown(boot.dispose);
    boot.read(sessionProvider);
    await _flush();
    await _flush();
    var state = boot.read(sessionProvider);
    expect(state.phase, SessionPhase.failed);
    expect(state.recoveryPending, isTrue);
    expect(state.actionLabel, '重试恢复');
    expect(state.error, contains('尚未恢复'));

    await boot.read(sessionProvider.notifier).retryRecovery();
    state = boot.read(sessionProvider);
    expect(state.phase, SessionPhase.idle);
    expect(state.recoveryPending, isFalse);
    expect(state.recovery?.recoveredSomething, isTrue);
  });

  test('连接后正常断开不保留上次会话的恢复提示', () async {
    engine.initialRecovery = _restoredReport();
    final boot = ProviderContainer(
      overrides: [networkEngineProvider.overrideWithValue(engine)],
    );
    addTearDown(boot.dispose);
    boot.read(sessionProvider);
    await _flush();
    await _flush();
    expect(boot.read(sessionProvider).recovery, isNotNull);

    final controller = boot.read(sessionProvider.notifier);
    controller.toggle();
    engine.pending.last.complete();
    await _flush();
    await _flush();
    expect(boot.read(sessionProvider).phase, SessionPhase.running);

    engine.stopReport = _restoredReport();
    await controller.stop();
    await _flush();
    final state = boot.read(sessionProvider);
    expect(state.phase, SessionPhase.idle);
    expect(state.recovery, isNull);
  });

  test('断开时部分恢复失败保持失败态并可再次恢复', () async {
    controller.toggle();
    engine.pending.single.complete();
    await _flush();
    await _flush();
    expect(container.read(sessionProvider).phase, SessionPhase.running);

    engine.stopReport = _pendingReport();
    await controller.stop();
    var state = container.read(sessionProvider);
    expect(state.phase, SessionPhase.failed);
    expect(state.recoveryPending, isTrue);
    expect(state.actionLabel, '重试恢复');
    expect(state.traffic.isEmpty, isTrue);

    engine.retryRecoveryReport = _restoredReport();
    await controller.retryRecovery();
    state = container.read(sessionProvider);
    expect(state.phase, SessionPhase.idle);
    expect(state.recoveryPending, isFalse);
    expect(state.actionLabel, '连接');
  });

  test('运行时失联按退避自动重连，成功后保留原会话计时', () async {
    controller.toggle();
    engine.pending.single.complete();
    await _flush();
    await _flush();
    final startedAt = container.read(sessionProvider).startedAt;
    final firstPlan = engine.plans.single;

    engine.controller.add(
      EngineLostEvent(
        sessionId: firstPlan.sessionId,
        revision: firstPlan.revision,
        failure: const EngineFailure(
          '本机内核意外退出（退出码 1）。',
          code: FailureCode.coreExited,
          step: FailureStep.running,
          retryable: true,
        ),
      ),
    );
    await _flush();
    var state = container.read(sessionProvider);
    expect(state.phase, SessionPhase.reconnecting);
    expect(state.reconnectAttempt, 1);
    expect(state.error, contains('1 秒后重试'));
    expect(state.startedAt, startedAt);

    await Future<void>.delayed(const Duration(milliseconds: 1150));
    expect(engine.plans, hasLength(2));
    expect(engine.plans.last.sessionId, firstPlan.sessionId);
    expect(engine.plans.last.revision, greaterThan(firstPlan.revision));
    engine.pending.last.complete();
    await _flush();
    await _flush();
    state = container.read(sessionProvider);
    expect(state.phase, SessionPhase.running);
    expect(state.reconnectAttempt, 0);
    expect(state.error, isNull);
    expect(state.startedAt, startedAt);
  });

  test('自动重连偏好关闭或不可重试时直接失败', () async {
    controller.toggle();
    engine.pending.single.complete();
    await _flush();
    await _flush();
    final plan = engine.plans.single;
    controller.setAutoReconnect(false);
    expect(container.read(sessionProvider).autoReconnect, isFalse);
    engine.controller.add(
      EngineLostEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        failure: const EngineFailure(
          '内核退出',
          code: FailureCode.coreExited,
          step: FailureStep.running,
          retryable: true,
        ),
      ),
    );
    await _flush();
    var state = container.read(sessionProvider);
    expect(state.phase, SessionPhase.failed);
    expect(state.startedAt, isNull);

    controller.toggle();
    engine.pending.last.complete();
    await _flush();
    await _flush();
    expect(container.read(sessionProvider).phase, SessionPhase.running);
    final secondPlan = engine.plans.last;
    engine.controller.add(
      EngineLostEvent(
        sessionId: secondPlan.sessionId,
        revision: secondPlan.revision,
        failure: const EngineFailure(
          '需要用户处理',
          code: FailureCode.permissionDenied,
          step: FailureStep.running,
          retryable: false,
        ),
      ),
    );
    await _flush();
    state = container.read(sessionProvider);
    expect(state.phase, SessionPhase.failed);
    expect(state.error, '需要用户处理');
  });

  test('重连等待中手动停止会取消定时器', () async {
    controller.toggle();
    engine.pending.single.complete();
    await _flush();
    await _flush();
    final plan = engine.plans.single;
    engine.controller.add(
      EngineLostEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        failure: const EngineFailure(
          '内核退出',
          code: FailureCode.coreExited,
          step: FailureStep.running,
          retryable: true,
        ),
      ),
    );
    await _flush();
    expect(container.read(sessionProvider).phase, SessionPhase.reconnecting);
    await controller.stop();
    expect(container.read(sessionProvider).phase, SessionPhase.idle);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(engine.plans, hasLength(1));
  });

  test('退避间隔逐步增加并封顶 30 秒', () {
    expect(
      [for (var i = 1; i <= 8; i++) SessionController.backoffSeconds(i)],
      [1, 2, 4, 8, 16, 30, 30, 30],
    );
  });

  test('停止进行中再次点击会在清理完成后发起新会话', () async {
    controller.toggle();
    controller.toggle();
    expect(container.read(sessionProvider).phase, SessionPhase.stopping);
    controller.toggle();
    await _flush();
    await _flush();
    expect(container.read(sessionProvider).phase, SessionPhase.connecting);
    expect(engine.plans, hasLength(2));
    expect(engine.plans.last.sessionId, isNot(engine.plans.first.sessionId));
    expect(engine.stops, [engine.plans.first.sessionId]);
    engine.pending.last.complete();
    await _flush();
    await _flush();
    expect(container.read(sessionProvider).phase, SessionPhase.running);
  });

  test('内核真实状态通过事件更新，过期事件被忽略', () async {
    controller.toggle();
    final plan = engine.plans.single;
    engine.pending.single.complete();
    await _flush();
    await _flush();
    engine.controller.add(
      EngineReadyEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        mode: RouteMode.direct,
        effectiveTun: false,
        effectiveProxy: true,
        latencyMs: 42,
        serverLabel: '测试节点',
      ),
    );
    engine.controller.add(
      EngineTrafficEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        traffic: const TrafficSnapshot(
          downBytesPerSecond: 2048,
          upBytesPerSecond: 1024,
          rxTotal: 4096,
          txTotal: 1024,
        ),
      ),
    );
    engine.controller.add(
      EngineTrafficEvent(
        sessionId: plan.sessionId,
        revision: plan.revision + 99,
        traffic: const TrafficSnapshot(rxTotal: 999999),
      ),
    );
    await _flush();
    final state = container.read(sessionProvider);
    expect(state.latencyMs, 42);
    expect(state.serverLabel, '测试节点');
    expect(state.effectiveProxy, isTrue);
    expect(state.traffic.rxTotal, 4096);
    expect(state.traffic.downBytesPerSecond, 2048);
  });
}
