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
  failed('重试连接');

  const SessionPhase(this.actionLabel);

  final String actionLabel;
}

class SessionPlan {
  const SessionPlan({
    required this.sessionId,
    required this.revision,
    required this.mode,
    required this.tun,
    required this.proxy,
    required this.lan,
  });

  final int sessionId;
  final int revision;
  final RouteMode mode;
  final bool tun;
  final bool proxy;
  final bool lan;
}

class SessionState {
  const SessionState({
    this.phase = SessionPhase.idle,
    this.tun = true,
    this.proxy = false,
    this.lanPreference = true,
    this.mode = RouteMode.rule,
    this.startedAt,
    this.error,
  });

  final SessionPhase phase;
  final bool tun;
  final bool proxy;
  final bool lanPreference;
  final RouteMode mode;
  final DateTime? startedAt;
  final String? error;

  bool get hasIntake => tun || proxy;
  bool get effectiveLan => mode == RouteMode.direct || lanPreference;
  bool get active =>
      phase == SessionPhase.running || phase == SessionPhase.connecting;

  String get label => switch (phase) {
    SessionPhase.idle => '未连接',
    SessionPhase.connecting => '正在连接',
    SessionPhase.running => mode == RouteMode.direct ? '直连中' : '已连接',
    SessionPhase.failed => '连接失败',
  };

  SessionState select({bool? tun, bool? proxy, bool? lan, RouteMode? mode}) {
    if ((tun == null || tun == this.tun) &&
        (proxy == null || proxy == this.proxy) &&
        (lan == null || lan == lanPreference) &&
        (mode == null || mode == this.mode)) {
      return this;
    }
    return SessionState(
      phase: phase,
      tun: tun ?? this.tun,
      proxy: proxy ?? this.proxy,
      lanPreference: lan ?? lanPreference,
      mode: mode ?? this.mode,
      startedAt: startedAt,
      error: error,
    );
  }

  SessionState transition(
    SessionPhase phase, {
    DateTime? startedAt,
    String? error,
  }) {
    return SessionState(
      phase: phase,
      tun: tun,
      proxy: proxy,
      lanPreference: lanPreference,
      mode: mode,
      startedAt: startedAt,
      error: error,
    );
  }
}
