import 'dart:async';

import '../domain/engine.dart';
import '../domain/session.dart';
import '../domain/usage.dart';

/// Runtime events sent by an engine after [NetworkEngine.activate] was called.
sealed class EngineEvent {
  const EngineEvent({required this.sessionId, required this.revision});

  final int sessionId;
  final int revision;
}

/// Confirms which inputs and mode the kernel actually applied.
class EngineReadyEvent extends EngineEvent {
  const EngineReadyEvent({
    required super.sessionId,
    required super.revision,
    required this.mode,
    required this.effectiveTun,
    required this.effectiveProxy,
    this.latencyMs,
    this.serverLabel,
    this.streamId = '',
    this.intakeWarning,
  });

  final RouteMode mode;
  final bool effectiveTun;
  final bool effectiveProxy;
  final int? latencyMs;
  final String? serverLabel;

  /// Identifies the kernel sampling stream started with this activation.
  final String streamId;

  /// The shared session stayed up, but an input could not be fully released.
  final EngineFailure? intakeWarning;
}

class EngineTrafficEvent extends EngineEvent {
  const EngineTrafficEvent({
    required super.sessionId,
    required super.revision,
    required this.traffic,
    this.streamId = '',
    this.sequence = 0,
    this.startedAt,
    this.sampledAt,
    this.rxDelta = 0,
    this.txDelta = 0,
    this.connections = const [],
    this.appDeltas = const [],
  });

  final TrafficSnapshot traffic;

  /// Identifies one kernel sampling stream. Sequence numbers are monotonic
  /// inside a stream and let the ledger drop duplicate deliveries.
  final String streamId;
  final int sequence;
  final DateTime? startedAt;
  final DateTime? sampledAt;

  /// Byte deltas of this sample, using the new total after a counter resets.
  final int rxDelta;
  final int txDelta;

  /// Live connections from the same sample; shown only in memory.
  final List<ActiveConnection> connections;

  /// Per-application byte deltas since the previous sample.
  final List<AppTrafficDelta> appDeltas;
}

/// The kernel exited unexpectedly or an established exit became unusable.
/// Any registry changes have already been cleaned up before this is emitted.
class EngineLostEvent extends EngineEvent {
  const EngineLostEvent({
    required super.sessionId,
    required super.revision,
    required this.failure,
  });

  final EngineFailure failure;
}

abstract class NetworkEngine {
  /// Starts or applies [plan]. Completes only when the selected inputs and the
  /// required exit have been verified. Throws [EngineFailure] otherwise.
  Future<void> activate(SessionPlan plan);

  /// Stops the session and restores every system change owned by it. Safe to
  /// call repeatedly and after failures. Returns a recovery report when the
  /// engine owns system state; null for the demo engine.
  Future<RecoveryReport?> stop(int sessionId);

  /// Runtime events for the current activation. Empty for demo engines.
  Stream<EngineEvent> get events => const Stream<EngineEvent>.empty();

  /// Re-checks the exit of the running session after a network change or
  /// resume. Returns the measured latency, or null when no remote exit is in
  /// use. Throws [EngineFailure] when the exit is no longer usable.
  Future<int?> probeExit() async => null;

  /// The current session's loopback proxy. Never substitute a direct request
  /// when a running session has lost its port.
  int? get mixedPort => null;

  /// Checks for existing proxy or PAC settings without taking ownership.
  void checkIdleProxy() {}

  /// Static diagnostics. Null for engines without diagnostics.
  Future<EngineSnapshot?> inspect() async => null;

  /// Recovers system changes left by a previous process (crash recovery).
  Future<RecoveryReport> recoverPending() async => const RecoveryReport.none();

  /// Whether a pending recovery can be retried explicitly.
  Future<RecoveryReport> retryRecovery() => recoverPending();
}
