import 'engine.dart';

enum RouteMode {
  rule('默认', '中国大陆网站直连，其他目标走个人服务器'),
  global('全局', '已接管的公网流量走个人服务器'),
  direct('直连', '已接管的流量直接联网');

  const RouteMode(this.label, this.description);

  final String label;
  final String description;
}

enum SessionPhase {
  idle('连接'),
  connecting('取消连接'),
  running('断开连接'),
  reconnecting('停止重连'),
  stopping('正在断开'),
  failed('重试连接');

  const SessionPhase(this.actionLabel);

  final String actionLabel;
}

/// The engine reports kernel counters. The session exposes the same shape
/// with cumulative bytes across all kernels used since the user connected.
class TrafficSnapshot {
  const TrafficSnapshot({
    this.downBytesPerSecond = 0,
    this.upBytesPerSecond = 0,
    this.rxTotal = 0,
    this.txTotal = 0,
  });

  const TrafficSnapshot.zero()
    : downBytesPerSecond = 0,
      upBytesPerSecond = 0,
      rxTotal = 0,
      txTotal = 0;

  final int downBytesPerSecond;
  final int upBytesPerSecond;
  final int rxTotal;
  final int txTotal;

  TrafficSnapshot get withoutRates =>
      TrafficSnapshot(rxTotal: rxTotal, txTotal: txTotal);

  bool get isEmpty =>
      downBytesPerSecond == 0 &&
      upBytesPerSecond == 0 &&
      rxTotal == 0 &&
      txTotal == 0;
}

class SessionPlan {
  const SessionPlan({
    required this.sessionId,
    required this.revision,
    required this.mode,
    required this.tun,
    required this.proxy,
    required this.lan,
    this.serverId,
    this.automaticSelection = false,
    this.rulesVersion = 0,
  });

  final int sessionId;
  final int revision;
  final RouteMode mode;
  final bool tun;
  final bool proxy;
  final bool lan;

  /// Chosen server profile. Null is valid only for [RouteMode.direct].
  final String? serverId;

  /// Load alternative exits into this kernel only in a multi-server policy.
  final bool automaticSelection;

  SessionPlan withServer(String id) => SessionPlan(
    sessionId: sessionId,
    revision: revision,
    mode: mode,
    tun: tun,
    proxy: proxy,
    lan: lan,
    serverId: id,
    rulesVersion: rulesVersion,
    automaticSelection: automaticSelection,
  );

  /// Policy rule set version compiled into the kernel configuration. A change
  /// while connected restarts the kernel with the new rule set.
  final int rulesVersion;

  bool get needsServer => mode != RouteMode.direct;
  bool get hasIntake => tun || proxy;

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'revision': revision,
    'mode': mode.name,
    'tun': tun,
    'proxy': proxy,
    'lan': lan,
    if (serverId != null) 'serverId': serverId,
    if (automaticSelection) 'automaticSelection': true,
    'rulesVersion': rulesVersion,
  };
}

class SessionState {
  const SessionState({
    this.phase = SessionPhase.idle,
    this.tun = false,
    this.proxy = true,
    this.lanPreference = true,
    this.mode = RouteMode.rule,
    this.startedAt,
    this.error,
    this.autoReconnect = true,
    this.failure,
    this.recovery,
    this.traffic = const TrafficSnapshot.zero(),
    this.engine,
    this.reconnectAttempt = 0,
    this.latencyMs,
    this.serverLabel,
    this.effectiveTun,
    this.effectiveProxy,
    this.effectiveMode,
  });

  final SessionPhase phase;
  final bool tun;
  final bool proxy;
  final bool lanPreference;
  final RouteMode mode;
  final DateTime? startedAt;
  final String? error;

  /// User preference. Applied only to unexpected runtime losses.
  final bool autoReconnect;

  /// Structured failure behind [error], when the engine supplied one.
  final EngineFailure? failure;

  /// Last cleanup or startup recovery report. May still contain pending items.
  final RecoveryReport? recovery;

  /// Traffic since the start of this session, independent of history retention.
  final TrafficSnapshot traffic;

  /// Static diagnostics for the selected engine (null when no engine exists).
  final EngineSnapshot? engine;

  /// How many automatic reconnect attempts have been made for this session.
  final int reconnectAttempt;
  final int? latencyMs;
  final String? serverLabel;

  /// What the kernel last confirmed as actually applied. Null means unknown.
  final bool? effectiveTun;
  final bool? effectiveProxy;
  final RouteMode? effectiveMode;

  bool get hasIntake => tun || proxy;
  bool get effectiveLan => mode == RouteMode.direct || lanPreference;
  bool get active =>
      phase == SessionPhase.connecting ||
      phase == SessionPhase.running ||
      phase == SessionPhase.reconnecting;
  bool get running => phase == SessionPhase.running;

  bool get recoveryPending => recovery?.hasPending ?? false;

  String get actionLabel => phase == SessionPhase.failed && recoveryPending
      ? '重试恢复'
      : phase.actionLabel;

  String get label => switch (phase) {
    SessionPhase.idle => '未连接',
    SessionPhase.connecting => '正在连接',
    SessionPhase.running => mode == RouteMode.direct ? '直连中' : '已连接',
    SessionPhase.reconnecting => '重连中',
    SessionPhase.stopping => '正在断开',
    SessionPhase.failed => '连接失败',
  };

  static const Object _keep = Object();

  SessionState copyWith({
    SessionPhase? phase,
    bool? tun,
    bool? proxy,
    bool? lanPreference,
    RouteMode? mode,
    Object? startedAt = _keep,
    Object? error = _keep,
    bool? autoReconnect,
    Object? failure = _keep,
    Object? recovery = _keep,
    TrafficSnapshot? traffic,
    Object? engine = _keep,
    int? reconnectAttempt,
    Object? latencyMs = _keep,
    Object? serverLabel = _keep,
    Object? effectiveTun = _keep,
    Object? effectiveProxy = _keep,
    Object? effectiveMode = _keep,
  }) {
    return SessionState(
      phase: phase ?? this.phase,
      tun: tun ?? this.tun,
      proxy: proxy ?? this.proxy,
      lanPreference: lanPreference ?? this.lanPreference,
      mode: mode ?? this.mode,
      startedAt: identical(startedAt, _keep)
          ? this.startedAt
          : startedAt as DateTime?,
      error: identical(error, _keep) ? this.error : error as String?,
      autoReconnect: autoReconnect ?? this.autoReconnect,
      failure: identical(failure, _keep)
          ? this.failure
          : failure as EngineFailure?,
      recovery: identical(recovery, _keep)
          ? this.recovery
          : recovery as RecoveryReport?,
      traffic: traffic ?? this.traffic,
      engine: identical(engine, _keep)
          ? this.engine
          : engine as EngineSnapshot?,
      reconnectAttempt: reconnectAttempt ?? this.reconnectAttempt,
      latencyMs: identical(latencyMs, _keep)
          ? this.latencyMs
          : latencyMs as int?,
      serverLabel: identical(serverLabel, _keep)
          ? this.serverLabel
          : serverLabel as String?,
      effectiveTun: identical(effectiveTun, _keep)
          ? this.effectiveTun
          : effectiveTun as bool?,
      effectiveProxy: identical(effectiveProxy, _keep)
          ? this.effectiveProxy
          : effectiveProxy as bool?,
      effectiveMode: identical(effectiveMode, _keep)
          ? this.effectiveMode
          : effectiveMode as RouteMode?,
    );
  }

  SessionState select({bool? tun, bool? proxy, bool? lan, RouteMode? mode}) {
    if ((tun == null || tun == this.tun) &&
        (proxy == null || proxy == this.proxy) &&
        (lan == null || lan == lanPreference) &&
        (mode == null || mode == this.mode)) {
      return this;
    }
    return copyWith(
      tun: tun ?? this.tun,
      proxy: proxy ?? this.proxy,
      lanPreference: lan ?? lanPreference,
      mode: mode ?? this.mode,
    );
  }

  /// Starts a fresh transition. Like the phase-1 helper it replaces the
  /// session timer and clears the previous error unless supplied again.
  SessionState transition(
    SessionPhase phase, {
    DateTime? startedAt,
    String? error,
  }) {
    return copyWith(
      phase: phase,
      startedAt: startedAt,
      error: error,
      failure: error == null ? null : failure,
    );
  }
}
