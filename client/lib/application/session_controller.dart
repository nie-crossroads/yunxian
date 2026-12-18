import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/session.dart';

abstract interface class NetworkEngine {
  /// Completes when the selected inputs and the required exit are ready.
  Future<void> activate(SessionPlan plan);
  void stop(int sessionId);
}

class EngineFailure implements Exception {
  const EngineFailure(this.message);
  final String message;
}

final networkEngineProvider = Provider<NetworkEngine?>((ref) => null);
final sessionProvider = NotifierProvider<SessionController, SessionState>(
  SessionController.new,
);

class SessionController extends Notifier<SessionState> {
  int _revision = 0;
  int _sessionId = 0;
  NetworkEngine? _engine;

  bool get canToggle => _engine != null && state.hasIntake;

  @override
  SessionState build() {
    final engine = ref.watch(networkEngineProvider);
    _engine = engine;
    ref.onDispose(() {
      _revision++;
      engine?.stop(_sessionId);
    });
    return const SessionState();
  }

  void toggle() {
    if (!canToggle) return;
    if (state.active) {
      stop();
    } else {
      _sessionId++;
      unawaited(_activate());
    }
  }

  void stop() {
    _revision++;
    _engine?.stop(_sessionId);
    state = state.transition(SessionPhase.idle);
  }

  void select({bool? tun, bool? proxy, bool? lan, RouteMode? mode}) {
    final selection = state.select(
      tun: tun,
      proxy: proxy,
      lan: lan,
      mode: mode,
    );
    if (identical(selection, state)) return;
    state = selection;
    if (!state.hasIntake) {
      stop();
    } else if (state.active) {
      unawaited(_activate());
    }
  }

  Future<void> _activate() async {
    final engine = _engine!;
    final revision = ++_revision;
    final startedAt = state.startedAt;
    final plan = SessionPlan(
      sessionId: _sessionId,
      revision: revision,
      mode: state.mode,
      tun: state.tun,
      proxy: state.proxy,
      lan: state.effectiveLan,
    );
    state = state.transition(SessionPhase.connecting, startedAt: startedAt);
    try {
      await engine.activate(plan);
      if (revision != _revision) return;
      state = state.transition(
        SessionPhase.running,
        startedAt: startedAt ?? DateTime.now(),
      );
    } catch (failure) {
      if (revision != _revision) return;
      engine.stop(plan.sessionId);
      state = state.transition(
        SessionPhase.failed,
        error: failure is EngineFailure ? failure.message : '接入失败，请重试。',
      );
    }
  }
}
