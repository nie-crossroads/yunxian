import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/engine.dart';
import '../domain/session.dart';
import '../infrastructure/storage/event_log.dart';
import 'engine.dart';
import 'extra_preferences.dart';
import 'intake_preferences.dart';
import 'rules_controller.dart';
import 'server_coordinator.dart';
import 'server_health.dart';
import 'system_signals.dart';
import 'usage_controller.dart';

export '../domain/engine.dart'
    show
        EngineFailure,
        EngineSnapshot,
        FailureCode,
        FailureStep,
        RecoveryItemKind,
        RecoveryItemReport,
        RecoveryItemState,
        RecoveryReport;
export 'engine.dart';

final networkEngineProvider = Provider<NetworkEngine?>((ref) => null);
final initialAutoReconnectProvider = Provider<bool>((ref) => true);
final serverHealthIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 30),
);
final sessionProvider = NotifierProvider<SessionController, SessionState>(
  SessionController.new,
);

class SessionController extends Notifier<SessionState> {
  int _revision = 0;
  int _networkVersion = 0;

  /// Used by manual checks to discard results after a connection or network change.
  (int, int) get checkVersion => (_revision, _networkVersion);
  bool _loginHandled = false;
  bool _manualIntent = false;
  bool _waitingForLoginNetwork = false;

  void cancelPendingLogin() {
    _manualIntent = true;
    if (_waitingForLoginNetwork) unawaited(stop());
  }

  late EventLog _log;
  int _sessionId = 0;
  NetworkEngine? _engine;
  StreamSubscription<EngineEvent>? _subscription;
  StreamSubscription<SystemSignal>? _signalSubscription;
  Timer? _retryTimer;
  Timer? _healthTimer;
  int _healthFailures = 0;
  bool _verifyAgain = false;
  bool _disposed = false;
  bool _startAfterStop = false;
  bool _shuttingDown = false;
  Future<void>? _cleanup;
  Future<void>? _serverChange;
  bool _networkOffline = false;
  bool _attempting = false;
  int _attemptRevision = -1;
  bool _verifying = false;
  bool _disconnecting = false;
  final Set<String> _failedServers = {};
  String? _activeServerId;

  bool get canConfigureServers =>
      !_shuttingDown &&
      _serverChange == null &&
      !ref.read(serverCoordinatorProvider).busy &&
      !state.recoveryPending &&
      (state.phase == SessionPhase.idle || state.phase == SessionPhase.failed);

  Future<void> configureServers(Future<void> Function() change) {
    final engine = _engine;
    if (engine == null || !canConfigureServers) {
      throw StateError('请先断开当前会话并处理待恢复的系统设置');
    }
    _manualIntent = true;
    return _serverChange = _configureServers(engine, change);
  }

  Future<void> _configureServers(
    NetworkEngine engine,
    Future<void> Function() change,
  ) async {
    try {
      await Future<void>.sync(change);
      if (_disposed) return;
      await ref.read(serverCoordinatorProvider.notifier).load();
      if (_disposed || _engine != engine) return;
      EngineSnapshot? snapshot;
      try {
        snapshot = await engine.inspect();
      } catch (_) {
        // A deletion is already committed. A failed self-check must not
        // report a failed save or keep showing the deleted server.
        if (_disposed || _engine != engine) return;
        snapshot = EngineSnapshot(
          engineName: state.engine?.engineName ?? '本机引擎',
          detail: '服务器资料已更新，但本机引擎自检失败。',
        );
      }
      _serverChange = null;
      if (!_disposed && _engine == engine) {
        state = state.copyWith(
          engine: snapshot,
          serverLabel: null,
          phase: SessionPhase.idle,
          error: null,
          failure: null,
        );
      }
    } finally {
      _serverChange = null;
    }
  }

  /// Re-reads static engine diagnostics, e.g. after updating region data.
  Future<void> refreshDiagnostics() async {
    final engine = _engine;
    if (engine == null) return;
    try {
      final snapshot = await engine.inspect();
      if (_disposed || _engine != engine) return;
      state = state.copyWith(engine: snapshot);
    } catch (error) {
      debugPrint('云弦引擎自检失败：$error');
    }
  }

  bool get canToggle {
    final engine = _engine;
    return !_shuttingDown &&
        _serverChange == null &&
        engine != null &&
        (state.active || !ref.read(serverCoordinatorProvider).busy) &&
        state.hasIntake;
  }

  @override
  SessionState build() {
    final engine = ref.watch(networkEngineProvider);
    _engine = engine;
    _log = ref.read(eventLogProvider);
    listenSelf((before, after) {
      if (before?.phase == after.phase &&
          before?.reconnectAttempt == after.reconnectAttempt &&
          before?.failure?.code == after.failure?.code) {
        return;
      }
      _log.record(
        RuntimeEvent.session,
        switch (after.phase) {
          SessionPhase.failed => Outcome.failed,
          SessionPhase.reconnecting => Outcome.waiting,
          SessionPhase.connecting || SessionPhase.stopping => Outcome.started,
          _ => Outcome.passed,
        },
        phase: after.phase,
        failure: after.failure?.code,
        step: after.failure?.step,
        attempt: after.reconnectAttempt > 0 ? after.reconnectAttempt : null,
      );
    });
    _disposed = false;
    _cancelHealth();
    _networkOffline = false;
    _attempting = false;
    _attemptRevision = -1;
    _verifying = false;
    _failedServers.clear();
    _activeServerId = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    unawaited(_signalSubscription?.cancel());
    _signalSubscription = ref
        .watch(systemSignalStreamProvider)
        .listen(
          _onSystemSignal,
          onError: (Object error, StackTrace stack) {
            debugPrint('云弦系统事件流异常：$error');
          },
        );
    if (engine != null) {
      _subscription = engine.events.listen(
        _onEvent,
        onError: (Object error, StackTrace stack) {
          debugPrint('云弦引擎事件流异常：$error');
        },
      );
    }
    unawaited(_bootstrap(engine));
    ref.listen<RulesUiState>(rulesProvider, (previous, next) {
      if (previous == null || previous.set.version == next.set.version) return;
      if (!_disposed &&
          !_shuttingDown &&
          state.active &&
          _retryTimer == null &&
          state.mode == RouteMode.rule) {
        unawaited(
          _activate(
            keepTraffic: true,
            isRetry: state.phase == SessionPhase.reconnecting,
          ),
        );
      }
    });
    ref.onDispose(() {
      _disposed = true;
      _cancelHealth();
      _retryTimer?.cancel();
      _retryTimer = null;
      _revision++;
      unawaited(_subscription?.cancel());
      unawaited(_signalSubscription?.cancel());
      unawaited(engine?.stop(_sessionId));
    });
    return ref
        .read(intakePreferencesProvider)
        .initialState(
          autoReconnect: ref.read(initialAutoReconnectProvider),
          loginAutoConnect:
              ref.read(loginLaunchProvider) &&
              ref.read(extrasProvider).autoConnect,
        );
  }

  /// Recovers system changes left by a previous process and loads diagnostics.
  Future<void> _bootstrap(NetworkEngine? engine) async {
    if (engine == null) return;
    final login = !_loginHandled && ref.read(loginLaunchProvider);
    _loginHandled = true;
    final requested = login && ref.read(extrasProvider).autoConnect;
    if (login && !requested) {
      _log.record(RuntimeEvent.autoConnect, Outcome.disabled);
    }
    RecoveryReport? report;
    EngineSnapshot? snapshot;
    try {
      report = await engine.recoverPending();
    } catch (error) {
      debugPrint('云弦启动恢复失败：$error');
    }
    try {
      snapshot = await engine.inspect();
    } catch (error) {
      debugPrint('云弦引擎自检失败：$error');
    }
    if (_disposed || _engine != engine) return;
    if (report == null || report.hadJournal) {
      _log.record(
        RuntimeEvent.recovery,
        report == null || report.hasPending ? Outcome.failed : Outcome.passed,
      );
    }
    var next = state.copyWith(engine: snapshot);
    if (report != null &&
        report.hadJournal &&
        state.phase == SessionPhase.idle) {
      if (report.hasPending) {
        final failure = EngineFailure(
          '上次会话尚未完成清理。${report.message ?? report.summary}',
          code: FailureCode.recoveryFailed,
          step: FailureStep.recover,
          retryable: true,
          recovery: report,
        );
        next = next.copyWith(
          phase: SessionPhase.failed,
          error: failure.message,
          failure: failure,
          recovery: report,
        );
      } else {
        next = next.copyWith(recovery: report);
      }
    }
    state = next;
    if (!requested) return;
    await ref.read(rulesProvider.notifier).ready;
    if (_disposed || _engine != engine || _shuttingDown) return;
    final rules = ref.read(rulesProvider);
    if (_manualIntent ||
        !ref.read(extrasProvider).autoConnect ||
        state.phase != SessionPhase.idle ||
        !canToggle ||
        report == null ||
        report.hasPending ||
        rules.loadError != null ||
        !rules.loaded) {
      final reason = report == null || report.hasPending
          ? FailureCode.recoveryFailed
          : rules.loadError != null
          ? FailureCode.configInvalid
          : null;
      _log.record(RuntimeEvent.autoConnect, Outcome.skipped, failure: reason);
      if (reason != null &&
          !_manualIntent &&
          state.phase == SessionPhase.idle) {
        state = state.copyWith(
          phase: SessionPhase.failed,
          error: reason == FailureCode.configInvalid
              ? '自动连接已暂停，请检查分流规则。'
              : '自动连接已暂停，请检查系统设置恢复状态。',
        );
      }
      return;
    }
    _sessionId++;
    _log.record(
      RuntimeEvent.autoConnect,
      _networkOffline ? Outcome.waiting : Outcome.started,
    );
    if (_networkOffline) {
      _waitingForLoginNetwork = true;
      state = state.copyWith(
        phase: SessionPhase.reconnecting,
        error: '正在等待网络，恢复后自动连接。',
      );
      return;
    }
    await _activate();
  }

  void toggle() {
    if (!canToggle) return;
    _manualIntent = true;
    final engine = _engine;
    if (engine == null) return;
    switch (state.phase) {
      case SessionPhase.connecting:
      case SessionPhase.running:
      case SessionPhase.reconnecting:
        unawaited(stop());
      case SessionPhase.stopping:
        // A rapid click while cleanup is finishing starts a fresh session once
        // cleanup has restored every setting. Nothing starts before that.
        _startAfterStop = true;
      case SessionPhase.failed:
        if (state.recoveryPending) {
          unawaited(retryRecovery());
        } else {
          _startAfterStop = false;
          _sessionId++;
          _failedServers.clear();
          _activeServerId = null;
          unawaited(_activate());
        }
      case SessionPhase.idle:
        _startAfterStop = false;
        _sessionId++;
        _failedServers.clear();
        _activeServerId = null;
        unawaited(_activate());
    }
  }

  /// Stops the session asynchronously. Safe to call repeatedly.
  Future<void> stop() {
    _waitingForLoginNetwork = false;
    _manualIntent = true;
    _cancelRetryTimer();
    final cleanup = _cleanup;
    if (cleanup != null) {
      _startAfterStop = false;
      return cleanup;
    }
    return _trackCleanup(_stop);
  }

  Future<void> shutdown() async {
    _shuttingDown = true;
    _startAfterStop = false;
    try {
      await _serverChange;
    } catch (_) {
      // The server settings page reports a failed edit.
    }
    final prober = ref.read(serverProberProvider);
    await Future.wait([
      stop(),
      if (prober != null) prober.shutdown(),
      ref.read(intakePreferencesProvider).flush(),
    ]);
    await ref.read(usageProvider.notifier).shutdown();
    await _log.flush();
  }

  Future<void> _trackCleanup(Future<void> Function() cleanup) {
    final done = Completer<void>();
    _cleanup = done.future;
    unawaited(
      Future<void>.sync(cleanup)
          .whenComplete(() {
            _cleanup = null;
          })
          .then(done.complete, onError: done.completeError),
    );
    return done.future;
  }

  Future<void> _stop() async {
    _cancelHealth();
    final engine = _engine;
    _revision++;
    _attempting = false;
    _attemptRevision = -1;
    _verifying = false;
    _failedServers.clear();
    _activeServerId = null;
    final revision = _revision;
    final previous = state;
    if (previous.phase == SessionPhase.idle &&
        previous.startedAt == null &&
        previous.failure == null) {
      // Idempotent safety cleanup (for example when the app exits while idle).
      await engine?.stop(_sessionId);
      return;
    }
    state = previous.copyWith(
      phase: SessionPhase.stopping,
      error: null,
      failure: null,
      latencyMs: null,
      effectiveTun: null,
      effectiveProxy: null,
      effectiveMode: null,
      reconnectAttempt: 0,
      traffic: const TrafficSnapshot.zero(),
    );
    if (engine == null) {
      _settleStopped(null);
      return;
    }
    RecoveryReport? report;
    try {
      report = await engine.stop(_sessionId);
    } catch (error) {
      debugPrint('云弦断开清理异常：$error');
      report = RecoveryReport(
        items: const [
          RecoveryItemReport(
            kind: RecoveryItemKind.recoveryJournal,
            state: RecoveryItemState.failed,
          ),
        ],
        time: DateTime.now(),
        hadJournal: true,
        message: '清理过程中出现异常，请重试恢复。',
      );
    }
    if (_disposed || revision != _revision) return;
    _settleStopped(report);
  }

  void _settleStopped(RecoveryReport? report) {
    _endUsage();
    final pending = report?.hasPending ?? false;
    if (pending) {
      _startAfterStop = false;
      final failure = EngineFailure(
        '断开后仍有项目待恢复。${report!.summary}',
        code: FailureCode.recoveryFailed,
        step: FailureStep.recover,
        retryable: true,
        recovery: report,
      );
      state = state.copyWith(
        phase: SessionPhase.failed,
        startedAt: null,
        error: failure.message,
        failure: failure,
        recovery: report,
        traffic: const TrafficSnapshot.zero(),
        latencyMs: null,
        effectiveTun: null,
        effectiveProxy: null,
        effectiveMode: null,
        reconnectAttempt: 0,
      );
      return;
    }
    state = state.copyWith(
      phase: SessionPhase.idle,
      startedAt: null,
      error: null,
      failure: null,
      traffic: const TrafficSnapshot.zero(),
      latencyMs: null,
      effectiveTun: null,
      effectiveProxy: null,
      effectiveMode: null,
      reconnectAttempt: 0,
      // A successful disconnect is not a recovery of a previous session. Keep
      // the settings page free of the misleading "已恢复上次会话的系统设置"
      // notice unless something is actually still pending (handled above).
      recovery: null,
    );
    if (_startAfterStop && state.hasIntake) {
      _startAfterStop = false;
      _sessionId++;
      unawaited(_activate());
    }
  }

  /// Retries restoring system settings that could not be undone earlier.
  Future<void> retryRecovery() async {
    final engine = _engine;
    if (engine == null) return;
    if (state.running &&
        state.failure?.code == FailureCode.intakeChangeFailed) {
      await _activate(keepTraffic: true);
      return;
    }
    if (state.active) return;
    await (_cleanup ?? _trackCleanup(() => _retryRecovery(engine)));
  }

  Future<void> _retryRecovery(NetworkEngine engine) async {
    _cancelRetryTimer();
    _revision++;
    final revision = _revision;
    state = state.copyWith(
      phase: SessionPhase.stopping,
      error: null,
      failure: null,
      traffic: const TrafficSnapshot.zero(),
      latencyMs: null,
    );
    RecoveryReport report;
    try {
      report = await engine.retryRecovery();
    } catch (error) {
      final unresolved = (state.recovery?.items ?? const <RecoveryItemReport>[])
          .where((item) => item.unresolved);
      report = RecoveryReport(
        items: [
          for (final item in unresolved)
            RecoveryItemReport(
              kind: item.kind,
              state: RecoveryItemState.failed,
              detail: '恢复时出现异常',
            ),
          if (unresolved.isEmpty)
            const RecoveryItemReport(
              kind: RecoveryItemKind.recoveryJournal,
              state: RecoveryItemState.failed,
            ),
        ],
        time: DateTime.now(),
        hadJournal: true,
        message: '恢复过程中出现异常，请重试。',
      );
    }
    if (_disposed || revision != _revision) return;
    if (report.hasPending) {
      final failure = EngineFailure(
        report.summary,
        code: FailureCode.recoveryFailed,
        step: FailureStep.recover,
        retryable: true,
        recovery: report,
      );
      state = state.copyWith(
        phase: SessionPhase.failed,
        error: failure.message,
        failure: failure,
        recovery: report,
        startedAt: null,
      );
    } else {
      state = state.copyWith(
        phase: SessionPhase.idle,
        error: null,
        failure: null,
        recovery: report,
        startedAt: null,
      );
    }
  }

  void select({bool? tun, bool? proxy, bool? lan, RouteMode? mode}) {
    final previous = state;
    final selection = state.select(
      tun: tun,
      proxy: proxy,
      lan: lan,
      mode: mode,
    );
    if (identical(selection, state)) return;
    _manualIntent = true;
    ref
        .read(intakePreferencesProvider)
        .save(tun: tun, proxy: proxy, lan: lan, mode: mode);
    state = selection;
    if (state.phase == SessionPhase.stopping) return;
    if (!state.hasIntake) {
      unawaited(stop());
      return;
    }
    if (state.phase == SessionPhase.reconnecting && _networkOffline) return;
    if (state.active) {
      final removingInput =
          previous.running &&
          previous.effectiveTun == true &&
          previous.effectiveProxy == true &&
          previous.mode == state.mode &&
          previous.effectiveLan == state.effectiveLan &&
          state.tun != state.proxy;
      unawaited(_activate(keepTraffic: removingInput));
    }
  }

  void setAutoReconnect(bool value) {
    if (state.autoReconnect == value) return;
    state = state.copyWith(autoReconnect: value);
    if (!value &&
        state.phase == SessionPhase.reconnecting &&
        !_disconnecting &&
        !_waitingForLoginNetwork) {
      _cancelRetryTimer();
      _revision++;
      final engine = _engine;
      state = state.copyWith(
        phase: SessionPhase.failed,
        error: state.error ?? '连接已中断，自动重连已关闭。',
        startedAt: null,
        traffic: const TrafficSnapshot.zero(),
        latencyMs: null,
        reconnectAttempt: 0,
      );
      unawaited(engine?.stop(_sessionId));
    }
  }

  Future<void> _activate({
    bool isRetry = false,
    bool keepTraffic = false,
    String? serverIdOverride,
  }) async {
    final engine = _engine;
    if (engine == null) return;
    if (!isRetry) {
      _cancelRetryTimer();
    }
    if (_disposed || _shuttingDown || engine != _engine) return;
    if (!state.hasIntake) return;
    if (_networkOffline) {
      if (!isRetry && !state.active) {
        state = state.copyWith(
          phase: SessionPhase.failed,
          error: '网络连接已断开，请恢复网络后再连接。',
        );
      }
      return;
    }
    final revision = ++_revision;
    _cancelHealth();
    _disconnecting = false;
    _verifying = false;
    final coordinator = state.mode == RouteMode.direct
        ? null
        : ref.read(serverCoordinatorProvider.notifier);
    final reuseActive =
        coordinator != null &&
        serverIdOverride == null &&
        _activeServerId != null &&
        _failedServers.isEmpty;
    final startedAt = state.startedAt;
    if (coordinator != null && !reuseActive && serverIdOverride == null) {
      final needsLoad = !coordinator.state.loaded;
      final needsProbe = coordinator.needsProbeBeforeConnect;
      if (needsLoad || needsProbe) {
        state = state.copyWith(
          phase: isRetry ? SessionPhase.reconnecting : SessionPhase.connecting,
          error: null,
          failure: null,
          latencyMs: null,
          traffic: state.traffic.withoutRates,
          reconnectAttempt: isRetry ? state.reconnectAttempt : 0,
          effectiveTun: null,
          effectiveProxy: null,
          effectiveMode: null,
          recovery: state.recoveryPending ? state.recovery : null,
        );
        _attempting = true;
        _attemptRevision = revision;
        if (needsLoad) {
          await coordinator.ensureLoaded();
          if (_disposed || revision != _revision || _shuttingDown) return;
        }
        if (coordinator.needsProbeBeforeConnect) {
          await coordinator.probeAll(forceImmediate: true);
          if (_disposed || revision != _revision || _shuttingDown) return;
        }
      }
    }
    final serverId =
        serverIdOverride ??
        (reuseActive ? _activeServerId : coordinator?.chooseForNewConnection());
    _activeServerId = serverId;
    final plan = SessionPlan(
      sessionId: _sessionId,
      revision: revision,
      mode: state.mode,
      tun: state.tun,
      proxy: state.proxy,
      lan: state.effectiveLan,
      serverId: serverId,
      automaticSelection: coordinator?.supportsAutomaticSwitch ?? false,
      rulesVersion: ref.read(rulesProvider).set.version,
    );
    if (isRetry) {
      state = state.copyWith(
        phase: SessionPhase.reconnecting,
        error: state.error,
        latencyMs: null,
        traffic: state.traffic.withoutRates,
      );
    } else {
      state = state.copyWith(
        phase: SessionPhase.connecting,
        error: null,
        failure: null,
        latencyMs: keepTraffic ? state.latencyMs : null,
        traffic: keepTraffic ? state.traffic : state.traffic.withoutRates,
        reconnectAttempt: 0,
        effectiveTun: keepTraffic ? state.effectiveTun : null,
        effectiveProxy: keepTraffic ? state.effectiveProxy : null,
        effectiveMode: keepTraffic ? state.effectiveMode : null,
        recovery: state.recoveryPending ? state.recovery : null,
      );
    }
    _attempting = true;
    _attemptRevision = revision;
    try {
      await engine.activate(plan);
      if (_disposed || revision != _revision) return;
      _failedServers.clear();
      state = state.copyWith(
        phase: SessionPhase.running,
        startedAt: startedAt ?? DateTime.now(),
        error: state.failure?.code == FailureCode.intakeChangeFailed
            ? state.error
            : null,
        failure: state.failure?.code == FailureCode.intakeChangeFailed
            ? state.failure
            : null,
        reconnectAttempt: 0,
        recovery: state.failure?.code == FailureCode.intakeChangeFailed
            ? state.recovery
            : null,
      );
      _scheduleHealth();
    } catch (error) {
      if (_disposed || revision != _revision) return;
      var failure = error is EngineFailure
          ? error
          : EngineFailure('接入失败，请重试。', cause: error, retryable: true);
      if (failure.code == FailureCode.cancelled) return;
      if (failure.recovery == null) {
        try {
          final report = await engine.stop(plan.sessionId);
          if (report != null) failure = failure.withRecovery(report);
        } catch (cleanupError) {
          debugPrint('云弦失败后清理异常：$cleanupError');
        }
        if (_disposed || revision != _revision) return;
      }
      String? nextServerId;
      if (coordinator != null &&
          serverId != null &&
          !_networkOffline &&
          failure.retryable &&
          !failure.recoveryPending &&
          _isServerFailure(failure.code) &&
          coordinator.supportsAutomaticSwitch) {
        _failedServers.add(serverId);
        coordinator.reportFailure(serverId, detail: failure.message);
        nextServerId = coordinator.selectAfterFailure(
          failedId: serverId,
          excluded: _failedServers,
        );
        if (nextServerId != null && _failedServers.contains(nextServerId)) {
          nextServerId = null;
        }
      }
      if (nextServerId != null) {
        final label = ref
            .read(serverCoordinatorProvider)
            .profileById(nextServerId)
            ?.label;
        state = state.copyWith(
          phase: SessionPhase.reconnecting,
          error: label == null
              ? '当前服务器不可用，正在切换到其他服务器…'
              : '当前服务器不可用，正在切换到「$label」…',
          failure: failure,
          latencyMs: null,
          traffic: state.traffic.withoutRates,
          effectiveTun: null,
          effectiveProxy: null,
          effectiveMode: null,
          recovery: failure.recovery ?? state.recovery,
        );
        _attempting = false;
        _attemptRevision = -1;
        _activeServerId = nextServerId;
        unawaited(
          _activate(
            isRetry: true,
            keepTraffic: keepTraffic,
            serverIdOverride: nextServerId,
          ),
        );
        return;
      }
      if (isRetry &&
          failure.retryable &&
          state.autoReconnect &&
          !failure.recoveryPending) {
        _attempting = false;
        _attemptRevision = -1;
        state = state.copyWith(
          phase: SessionPhase.reconnecting,
          error: '重连失败：${failure.message}',
          failure: failure,
          latencyMs: null,
          recovery: failure.recovery ?? state.recovery,
        );
        _scheduleReconnect();
        return;
      }
      _endUsage();
      _failedServers.clear();
      _activeServerId = null;
      state = state.copyWith(
        phase: SessionPhase.failed,
        error: failure.message,
        failure: failure,
        startedAt: null,
        latencyMs: null,
        traffic: const TrafficSnapshot.zero(),
        reconnectAttempt: 0,
        effectiveTun: null,
        effectiveProxy: null,
        effectiveMode: null,
        recovery: failure.recovery ?? state.recovery,
      );
    } finally {
      if (_attemptRevision == revision) {
        _attempting = false;
        _attemptRevision = -1;
      }
    }
  }

  static bool _isServerFailure(FailureCode code) =>
      code == FailureCode.exitTimeout || code == FailureCode.exitUnreachable;

  void _endUsage() {
    if (_disposed) return;
    try {
      ref.read(usageProvider.notifier).clearConnections();
    } catch (error) {
      debugPrint('云弦流量统计收尾失败：$error');
    }
  }

  void _recordTraffic(EngineTrafficEvent event) {
    if (!ref.read(usageProvider.notifier).recordTraffic(event)) return;
    // The final sample on manual stop belongs only in history. A plan
    // change, on the other hand, is still part of this session.
    if (state.phase == SessionPhase.stopping) return;
    final sample = event.traffic;
    final previous = state.traffic;
    final rates = state.running ? sample : const TrafficSnapshot.zero();
    state = state.copyWith(
      traffic: event.streamId.isEmpty
          ? sample
          : TrafficSnapshot(
              downBytesPerSecond: rates.downBytesPerSecond,
              upBytesPerSecond: rates.upBytesPerSecond,
              rxTotal:
                  previous.rxTotal + (event.rxDelta < 0 ? 0 : event.rxDelta),
              txTotal:
                  previous.txTotal + (event.txDelta < 0 ? 0 : event.txDelta),
            ),
    );
  }

  void _onEvent(EngineEvent event) {
    if (_disposed) return;
    if (event.sessionId != _sessionId) return;
    if (event.revision != _revision) {
      if (event is EngineTrafficEvent &&
          event.revision < _revision &&
          event.streamId.isNotEmpty &&
          (state.phase == SessionPhase.connecting ||
              state.phase == SessionPhase.reconnecting ||
              state.phase == SessionPhase.stopping)) {
        if (ref.read(usageProvider).ledger.activeStreamId == event.streamId) {
          _recordTraffic(event);
        }
      }
      return;
    }
    switch (event) {
      case EngineProbeEvent():
        _log.record(
          RuntimeEvent.exitProbe,
          event.failure == null ? Outcome.passed : Outcome.failed,
          step: FailureStep.verifyExit,
          failure: event.failure,
          attempt: event.attempt,
          elapsedMs: event.elapsedMs,
          status: event.status,
        );
      case EngineReadyEvent():
        if (event.streamId.isNotEmpty) {
          ref.read(usageProvider.notifier).beginStream(event.streamId);
        }
        state = state.copyWith(
          latencyMs: event.latencyMs,
          serverLabel: event.serverLabel,
          effectiveMode: event.mode,
          effectiveTun: event.effectiveTun,
          effectiveProxy: event.effectiveProxy,
          error: event.intakeWarning?.message,
          failure: event.intakeWarning,
          recovery:
              event.intakeWarning?.recovery ??
              (state.phase == SessionPhase.connecting ? null : state.recovery),
        );
        final activeServer = _activeServerId;
        if (activeServer != null) {
          ref
              .read(serverCoordinatorProvider.notifier)
              .reportActivated(activeServer, event.latencyMs);
        }
      case EngineTrafficEvent():
        if (state.running) _recordTraffic(event);
      case EngineLostEvent():
        if (state.phase != SessionPhase.running) return;
        _handleLost(event.failure);
    }
  }

  void _onSystemSignal(SystemSignal signal) {
    if (_disposed || _shuttingDown) return;
    _networkVersion++;
    _log.record(
      RuntimeEvent.network,
      Outcome.started,
      signal: signal.kind,
      phase: state.phase,
    );
    switch (signal.kind) {
      case SystemSignalKind.offline:
        _networkOffline = true;
        if (state.running ||
            state.phase == SessionPhase.connecting ||
            (state.phase == SessionPhase.reconnecting &&
                _attempting &&
                !_disconnecting)) {
          unawaited(
            _disconnectLost(
              const EngineFailure(
                '网络连接已断开。',
                code: FailureCode.networkLost,
                step: FailureStep.running,
                retryable: true,
              ),
            ),
          );
        } else if (state.phase == SessionPhase.reconnecting) {
          _cancelRetryTimer();
          state = state.copyWith(error: '网络连接已断开，恢复后继续重试。');
        }
      case SystemSignalKind.online:
        _networkOffline = false;
        if (_waitingForLoginNetwork) {
          _waitingForLoginNetwork = false;
          _log.record(RuntimeEvent.autoConnect, Outcome.started);
          unawaited(_activate());
          return;
        }
        if (state.phase == SessionPhase.reconnecting && !_attempting) {
          _cancelRetryTimer();
          unawaited(_activate(isRetry: true));
        }
      case SystemSignalKind.networkChanged:
        if (state.phase == SessionPhase.running) {
          unawaited(_verifyRunningExit());
        }
      case SystemSignalKind.resumed:
        if (state.phase == SessionPhase.running) {
          unawaited(_verifyRunningExit());
        } else if (state.phase == SessionPhase.reconnecting &&
            !_networkOffline &&
            !_attempting) {
          _cancelRetryTimer();
          unawaited(_activate(isRetry: true));
        }
    }
  }

  void _cancelHealth() {
    _healthTimer?.cancel();
    _healthTimer = null;
    _healthFailures = 0;
    _verifyAgain = false;
  }

  void _scheduleHealth() {
    _healthTimer?.cancel();
    if (_disposed ||
        _shuttingDown ||
        _networkOffline ||
        !state.running ||
        state.mode == RouteMode.direct ||
        _activeServerId == null) {
      return;
    }
    _healthTimer = Timer(ref.read(serverHealthIntervalProvider), () {
      unawaited(_verifyRunningExit(scheduled: true));
    });
  }

  Future<void> _checkOnline(NetworkEngine engine, String activeId) async {
    final revision = _revision;
    final networkVersion = _networkVersion;
    bool live() =>
        !_disposed &&
        !_shuttingDown &&
        !_networkOffline &&
        _revision == revision &&
        state.running;
    bool current() => live() && networkVersion == _networkVersion;
    final coordinator = ref.read(serverCoordinatorProvider.notifier);
    final pool = ref.read(serverCoordinatorProvider);
    final round = await probeOnlineServers(
      engine: engine,
      activeId: activeId,
      alternatives: [
        if (coordinator.supportsAutomaticSwitch)
          for (final p in pool.profiles)
            if (p.id != activeId) p.id,
      ],
      isCurrent: current,
    );
    if (!current()) return;
    final failure = round.failure;
    if (failure?.code == FailureCode.cancelled) return;
    if (failure != null) {
      _log.record(
        RuntimeEvent.healthCheck,
        Outcome.failed,
        failure: failure.code,
        step: failure.step,
        attempt: ++_healthFailures,
      );
      if (!_isServerFailure(failure.code)) {
        // Changing a server cannot repair a lost proxy or TUN input.
        await _disconnectLost(failure);
        return;
      }
    } else {
      if (_healthFailures != 0) {
        _log.record(RuntimeEvent.healthCheck, Outcome.passed);
      }
      _healthFailures = 0;
    }
    final confirmedFailure = _healthFailures >= 2;
    final target = coordinator.recordOnlineRound(
      activeId: activeId,
      results: round.results,
      confirmedFailure: confirmedFailure,
    );
    if (!current()) return;
    final latency = round.results
        .firstWhere((r) => r.serverId == activeId)
        .latencyMs;
    if (state.latencyMs != latency) state = state.copyWith(latencyMs: latency);
    if (target != null && current() && engine is OnlineServerEngine) {
      final delay = round.results
          .firstWhere((r) => r.serverId == target)
          .latencyMs!;
      final bool switched;
      try {
        switched = await (engine as OnlineServerEngine).switchServer(
          target,
          revision: revision,
          latencyMs: delay,
        );
      } catch (_) {
        if (!live()) return;
        _log.record(
          RuntimeEvent.serverSwitch,
          Outcome.failed,
          step: FailureStep.verifyExit,
        );
        await _disconnectLost(
          const EngineFailure(
            '无法确认切换后的出口，请重新连接。',
            code: FailureCode.exitUnreachable,
            step: FailureStep.verifyExit,
            retryable: true,
          ),
        );
        return;
      }
      // A network notification during PUT queues a fresh check. The verified
      // route still belongs to this revision and must be published first.
      if (!live()) return;
      _log.record(
        RuntimeEvent.serverSwitch,
        switched ? Outcome.passed : Outcome.failed,
      );
      if (switched) {
        _activeServerId = target;
        _networkVersion++;
        _healthFailures = 0;
        coordinator.reportActivated(target, delay);
        state = state.copyWith(
          serverLabel: pool.profileById(target)?.label,
          latencyMs: delay,
        );
        return;
      }
      coordinator.resetOnlineChecks();
    }
    if (confirmedFailure && failure != null && current()) {
      await _disconnectLost(failure);
    }
  }

  Future<void> _verifyRunningExit({bool scheduled = false}) async {
    final engine = _engine;
    if (engine == null ||
        _disposed ||
        _shuttingDown ||
        _networkOffline ||
        _attempting ||
        state.phase != SessionPhase.running) {
      return;
    }
    final active = _activeServerId;
    if (!scheduled && active != null) {
      _healthFailures = 0;
      ref.read(serverCoordinatorProvider.notifier).resetOnlineChecks();
    }
    if (_verifying) {
      if (!scheduled) _verifyAgain = true;
      return;
    }
    _healthTimer?.cancel();
    final revision = _revision;
    _verifying = true;
    try {
      if (active != null && state.mode != RouteMode.direct) {
        await _checkOnline(engine, active);
        return;
      }
      final latency = await engine.probeExit();
      if (_disposed || revision != _revision || !state.running) return;
      _log.record(RuntimeEvent.exitProbe, Outcome.passed);
      if (latency != null) {
        state = state.copyWith(latencyMs: latency);
      }
    } on EngineFailure catch (failure) {
      if (_disposed || revision != _revision || !state.running) return;
      if (failure.code == FailureCode.cancelled) return;
      _log.record(
        RuntimeEvent.exitProbe,
        Outcome.failed,
        failure: failure.code,
        step: failure.step,
      );
      await _disconnectLost(failure);
    } catch (error) {
      if (_disposed || revision != _revision || !state.running) return;
      await _disconnectLost(
        EngineFailure('出口复核失败。', retryable: true, cause: error),
      );
    } finally {
      if (revision == _revision) {
        _verifying = false;
        if (_verifyAgain) {
          _verifyAgain = false;
          unawaited(_verifyRunningExit());
        } else {
          _scheduleHealth();
        }
      }
    }
  }

  // EngineLostEvent already includes cleanup. System signals and failed
  // probes leave the kernel running, so release owned inputs before retrying.
  Future<void> _disconnectLost(EngineFailure failure) async {
    _cancelHealth();
    final revision = ++_revision;
    _verifying = false;
    _disconnecting = true;
    _attempting = true;
    _attemptRevision = revision;
    state = state.copyWith(
      phase: SessionPhase.reconnecting,
      error: failure.message,
      traffic: state.traffic.withoutRates,
    );
    RecoveryReport? report;
    try {
      report = await _engine?.stop(_sessionId);
    } catch (_) {
      report = RecoveryReport(
        items: const [
          RecoveryItemReport(
            kind: RecoveryItemKind.recoveryJournal,
            state: RecoveryItemState.failed,
          ),
        ],
        time: DateTime.now(),
        hadJournal: true,
        message: '清理过程中出现异常，请重试恢复。',
      );
    }
    if (_disposed || revision != _revision) return;
    _disconnecting = false;
    _attempting = false;
    _attemptRevision = -1;
    if (report?.hasPending == true) {
      _settleStopped(report);
      return;
    }
    _handleLost(failure.withRecovery(report));
    if (failure.code == FailureCode.networkLost &&
        !_networkOffline &&
        state.phase == SessionPhase.reconnecting) {
      _cancelRetryTimer();
      await _activate(isRetry: true);
    }
  }

  void _handleLost(EngineFailure failure) {
    if (failure.code == FailureCode.cancelled) return;
    if (state.phase != SessionPhase.running &&
        state.phase != SessionPhase.reconnecting) {
      return;
    }
    _cancelHealth();
    if (state.autoReconnect && failure.retryable && !failure.recoveryPending) {
      _endUsage();
      state = state.copyWith(
        phase: SessionPhase.reconnecting,
        error: '连接中断：${failure.message}',
        failure: failure,
        traffic: state.traffic.withoutRates,
        latencyMs: null,
        reconnectAttempt: 0,
        effectiveTun: null,
        effectiveProxy: null,
        effectiveMode: null,
        recovery: failure.recovery ?? state.recovery,
      );
      _scheduleReconnect();
      return;
    }
    _endUsage();
    _failedServers.clear();
    _activeServerId = null;
    state = state.copyWith(
      phase: SessionPhase.failed,
      error: failure.message,
      failure: failure,
      startedAt: null,
      traffic: const TrafficSnapshot.zero(),
      latencyMs: null,
      reconnectAttempt: 0,
      effectiveTun: null,
      effectiveProxy: null,
      effectiveMode: null,
      recovery: failure.recovery ?? state.recovery,
    );
  }

  static int backoffSeconds(int attempt) {
    if (attempt <= 1) return 1;
    if (attempt == 2) return 2;
    if (attempt == 3) return 4;
    if (attempt == 4) return 8;
    if (attempt == 5) return 16;
    return 30;
  }

  void _scheduleReconnect() {
    final attempt = state.reconnectAttempt + 1;
    final delay = backoffSeconds(attempt);
    if (_networkOffline) {
      _retryTimer?.cancel();
      _retryTimer = null;
      state = state.copyWith(
        reconnectAttempt: attempt,
        error: '网络连接已断开，恢复后继续重试。',
      );
      return;
    }
    state = state.copyWith(
      reconnectAttempt: attempt,
      error: '连接中断，$delay 秒后重试（第 $attempt 次）…',
    );
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(seconds: delay), () {
      _retryTimer = null;
      if (_disposed) return;
      if (!state.autoReconnect || state.phase != SessionPhase.reconnecting) {
        return;
      }
      if (_networkOffline) return;
      if (_failedServers.isNotEmpty) {
        _failedServers.clear();
        _activeServerId = null;
      }
      unawaited(_activate(isRetry: true));
    });
  }

  void _cancelRetryTimer() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }
}
