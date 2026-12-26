import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/system_signals.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/domain/server_selection.dart';
import 'package:yunxian/domain/session.dart';

import 'support/fakes.dart';

Future<void> _flush() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _Harness {
  _Harness({
    ServerSelectionMode mode = ServerSelectionMode.manual,
    List<ServerProfile>? servers,
    bool autoReconnect = true,
  }) : signals = StreamController<SystemSignal>.broadcast() {
    engine = EventEngine();
    container = ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        systemSignalStreamProvider.overrideWithValue(signals.stream),
        initialAutoReconnectProvider.overrideWithValue(autoReconnect),
        if (servers != null) ...[
          serverCatalogProvider.overrideWithValue(MemoryServerCatalog(servers)),
          serverProberProvider.overrideWithValue(FakeServerProber()),
          initialServerSelectionProvider.overrideWithValue(mode),
        ],
      ],
    );
    session = container.read(sessionProvider.notifier);
  }

  final StreamController<SystemSignal> signals;
  late final EventEngine engine;
  late final ProviderContainer container;
  late final SessionController session;

  Future<void> start() async {
    await _flush();
    session.toggle();
    await _flush();
    engine.pending.last.complete();
    await _flush();
    expect(container.read(sessionProvider).phase, SessionPhase.running);
  }

  Future<void> emit(SystemSignalKind kind) async {
    signals.add(SystemSignal(kind, at: DateTime(2026, 1, 1)));
    await _flush();
  }

  Future<void> dispose() async {
    container.dispose();
    await signals.close();
    await engine.dispose();
  }
}

void main() {
  test('运行中断网进入等待且不建重连定时器，恢复在线后立即重试', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();
    expect(harness.engine.plans, hasLength(1));

    await harness.emit(SystemSignalKind.offline);
    var state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.reconnecting);
    expect(state.error, contains('网络连接已断开'));
    expect(state.reconnectAttempt, 1);
    expect(harness.engine.plans, hasLength(1));

    // 离线期间的唤醒或恢复信号不应制造额外尝试。
    await harness.emit(SystemSignalKind.resumed);
    await harness.emit(SystemSignalKind.resumed);
    expect(harness.engine.plans, hasLength(1));

    await harness.emit(SystemSignalKind.online);
    expect(harness.engine.plans, hasLength(2));
    expect(
      harness.engine.plans.last.sessionId,
      harness.engine.plans.first.sessionId,
    );

    harness.engine.pending.last.complete();
    await _flush();
    state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.running);
    expect(state.error, isNull);
    expect(state.reconnectAttempt, 0);
  }, timeout: const Timeout(Duration(seconds: 10)));

  test('在线信号在已尝试中不重复触发重连，避免重连风暴', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();

    await harness.emit(SystemSignalKind.offline);
    await harness.emit(SystemSignalKind.online);
    expect(harness.engine.plans, hasLength(2));
    // 重试尚未结束时再次收到在线和唤醒信号，不追加连接尝试。
    await harness.emit(SystemSignalKind.online);
    await harness.emit(SystemSignalKind.resumed);
    expect(harness.engine.plans, hasLength(2));

    harness.engine.pending.last.complete();
    await _flush();
    expect(harness.container.read(sessionProvider).phase, SessionPhase.running);
  });

  test('手动断开中止重连，之后网络事件不会自动恢复连接', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();
    await harness.emit(SystemSignalKind.offline);
    await harness.emit(SystemSignalKind.online);
    expect(
      harness.container.read(sessionProvider).phase,
      SessionPhase.reconnecting,
    );

    await harness.session.stop();
    await _flush();
    expect(harness.container.read(sessionProvider).phase, SessionPhase.idle);
    final attempts = harness.engine.plans.length;

    await harness.emit(SystemSignalKind.resumed);
    await harness.emit(SystemSignalKind.online);
    await harness.emit(SystemSignalKind.networkChanged);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    await _flush();
    expect(harness.engine.plans, hasLength(attempts));
    expect(harness.container.read(sessionProvider).phase, SessionPhase.idle);
  }, timeout: const Timeout(Duration(seconds: 10)));

  test('切换网络后复核出口并更新延迟；探测失败进入重连', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();
    var latency = 55;
    harness.engine.exitProbe = () async => latency;

    await harness.emit(SystemSignalKind.networkChanged);
    expect(harness.engine.exitProbeCalls, 1);
    var state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.running);
    expect(state.latencyMs, 55);

    // 返回 null 表示未运行在需要探测的模式，保持现有延迟。
    harness.engine.exitProbe = () async => null;
    await harness.emit(SystemSignalKind.resumed);
    expect(harness.engine.exitProbeCalls, 2);
    state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.running);
    expect(state.latencyMs, 55);

    // 出口复核失败视为失联。
    harness.engine.exitProbe = () async => throw const EngineFailure(
      '当前服务器出口已不可用。',
      code: FailureCode.exitUnreachable,
      step: FailureStep.verifyExit,
      retryable: true,
    );
    await harness.emit(SystemSignalKind.networkChanged);
    expect(harness.engine.exitProbeCalls, 3);
    state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.reconnecting);
    expect(state.failure?.code, FailureCode.exitUnreachable);
    expect(state.failure?.message, contains('当前服务器出口已不可用'));
    expect(state.error, contains('重试'));
    await harness.session.stop();
    await _flush();
    expect(harness.container.read(sessionProvider).phase, SessionPhase.idle);
  });

  test('唤醒时正在重连则立即重试，离线时忽略', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();

    // 先让出口复核失败进入重连并排定退避定时器。
    harness.engine.exitProbe = () async => throw const EngineFailure(
      '当前服务器出口探测超时。',
      code: FailureCode.exitTimeout,
      step: FailureStep.verifyExit,
      retryable: true,
    );
    await harness.emit(SystemSignalKind.networkChanged);
    expect(
      harness.container.read(sessionProvider).phase,
      SessionPhase.reconnecting,
    );
    expect(harness.engine.plans, hasLength(1));

    // 离线后覆盖重连提示且不重试。
    await harness.emit(SystemSignalKind.offline);
    await harness.emit(SystemSignalKind.resumed);
    expect(harness.engine.plans, hasLength(1));

    // 在线恢复后立即重试，不等退避。
    await harness.emit(SystemSignalKind.online);
    expect(harness.engine.plans, hasLength(2));
    harness.engine.pending.last.complete();
    await _flush();
    expect(harness.container.read(sessionProvider).phase, SessionPhase.running);
    await harness.session.stop();
    await _flush();
  });

  test('重试期间再次断网时忽略已取消尝试的就绪结果', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();
    await harness.emit(SystemSignalKind.offline);
    await harness.emit(SystemSignalKind.online);
    final stale = harness.engine.pending.last;
    await harness.emit(SystemSignalKind.offline);
    stale.complete();
    await _flush();
    expect(
      harness.container.read(sessionProvider).phase,
      SessionPhase.reconnecting,
    );
    expect(harness.engine.stops, hasLength(2));
    await harness.emit(SystemSignalKind.online);
    expect(harness.engine.plans, hasLength(3));
  });

  test('断网时系统代理恢复失败必须先处理恢复', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();
    harness.engine.stopReport = RecoveryReport(
      items: const [
        RecoveryItemReport(
          kind: RecoveryItemKind.proxyEnable,
          state: RecoveryItemState.failed,
        ),
      ],
      time: DateTime.now(),
      hadJournal: true,
    );
    await harness.emit(SystemSignalKind.offline);
    await harness.emit(SystemSignalKind.online);
    expect(harness.container.read(sessionProvider).recoveryPending, isTrue);
    expect(harness.engine.plans, hasLength(1));
  });

  test('旧会话延迟返回的出口错误不能中断新会话', () async {
    final harness = _Harness();
    addTearDown(harness.dispose);
    await harness.start();
    final probe = Completer<int?>();
    harness.engine.exitProbe = () => probe.future;
    await harness.emit(SystemSignalKind.networkChanged);
    await harness.session.stop();
    await harness.start();
    probe.completeError(const EngineFailure('旧出口失联', retryable: true));
    await _flush();
    expect(harness.container.read(sessionProvider).phase, SessionPhase.running);
  });

  test('关闭自动重连时网络事件不触发重试', () async {
    final harness = _Harness(autoReconnect: false);
    addTearDown(harness.dispose);
    await harness.start();
    await harness.emit(SystemSignalKind.offline);
    var state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.failed);
    expect(state.failure?.code, FailureCode.networkLost);
    expect(harness.engine.stops, [harness.engine.plans.single.sessionId]);

    await harness.emit(SystemSignalKind.online);
    await harness.emit(SystemSignalKind.resumed);
    expect(harness.engine.plans, hasLength(1));
    state = harness.container.read(sessionProvider);
    expect(state.phase, SessionPhase.failed);
  });
}
