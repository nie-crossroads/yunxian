import 'server.dart';

/// How the client chooses among multiple user-owned servers.
enum ServerSelectionMode {
  manual('手动切换', '只使用手动指定的服务器。失联后按自动重连设置处理，不自动切换。'),
  auto('自动择优', '当前出口失联，或同一台服务器连续两轮延迟比当前低至少 20% 且相差至少 15 ms 时，切换到延迟最低的可用服务器。'),
  failover('故障转移', '首选服务器失联时切换到备用服务器。首选服务器连续两轮可用后自动切回。');

  const ServerSelectionMode(this.label, this.description);

  final String label;
  final String description;

  static ServerSelectionMode parse(String? name) => values.firstWhere(
    (mode) => mode.name == name,
    orElse: () => ServerSelectionMode.manual,
  );
}

/// Last known availability of one server.
class ServerHealth {
  const ServerHealth({
    required this.serverId,
    required this.reachable,
    this.latencyMs,
    this.probedAt,
    this.detail,
  });

  final String serverId;
  final bool reachable;
  final int? latencyMs;
  final DateTime? probedAt;
  final String? detail;

  bool get measured => reachable && latencyMs != null;
}

/// Pure selection logic with hysteresis so short-lived latency changes or a
/// single failed probe do not flap between servers.
class ServerSelector {
  ServerSelector({
    this.stableProbes = 2,
    this.improvementRatio = 0.2,
    this.minImprovementMs = 15,
  });

  /// Consecutive better measurements required before switching.
  final int stableProbes;

  /// Required relative latency improvement for [ServerSelectionMode.auto].
  final double improvementRatio;

  /// Required absolute latency improvement in milliseconds.
  final int minImprovementMs;

  String? _currentId;
  String? _pendingId;
  int _pendingCount = 0;
  String? _recoveryId;
  int _recoveryCount = 0;

  String? get currentId => _currentId;

  void reset([String? id]) {
    _currentId = id;
    _pendingId = null;
    _pendingCount = 0;
    _recoveryId = null;
    _recoveryCount = 0;
  }

  String? choose({
    required List<ServerProfile> profiles,
    required ServerSelectionMode mode,
    required String? preferredId,
    required Map<String, ServerHealth> health,
    Set<String> exclude = const <String>{},
    bool forceImmediate = false,
  }) {
    if (profiles.isEmpty) return null;
    final candidates = <ServerProfile>[
      for (final profile in profiles)
        if (!exclude.contains(profile.id)) profile,
    ];
    if (candidates.isEmpty) {
      _currentId = null;
      return null;
    }
    final preferred = _exists(candidates, preferredId)
        ? preferredId!
        : candidates.first.id;
    switch (mode) {
      case ServerSelectionMode.manual:
        return _settle(preferred);
      case ServerSelectionMode.auto:
        return _chooseAuto(
          candidates,
          preferred,
          health,
          forceImmediate: forceImmediate,
        );
      case ServerSelectionMode.failover:
        return _chooseFailover(candidates, preferred, health);
    }
  }

  /// Switches the active server and clears every pending hysteresis counter.
  String _settle(String id) {
    _currentId = id;
    _pendingId = null;
    _pendingCount = 0;
    _recoveryId = null;
    _recoveryCount = 0;
    return id;
  }

  /// Keeps the active server while preserving in-flight recovery counts.
  String _stay(String id) {
    _currentId = id;
    _pendingId = null;
    _pendingCount = 0;
    return id;
  }

  String _chooseAuto(
    List<ServerProfile> candidates,
    String preferred,
    Map<String, ServerHealth> health, {
    required bool forceImmediate,
  }) {
    final current = _exists(candidates, _currentId) ? _currentId! : null;
    final currentHealth = current == null ? null : health[current];
    final currentHealthy = currentHealth != null && currentHealth.reachable;
    final best = _bestByLatency(candidates, health);
    if (current != null &&
        currentHealthy &&
        !forceImmediate &&
        currentHealth.latencyMs != null) {
      if (best == null || best.id == current) {
        _pendingId = null;
        _pendingCount = 0;
        return current;
      }
      final bestHealth = health[best.id]!;
      final bestLatency = bestHealth.latencyMs!;
      final currentLatency = currentHealth.latencyMs!;
      final better =
          bestLatency <= currentLatency * (1 - improvementRatio) &&
          currentLatency - bestLatency >= minImprovementMs;
      if (!better) {
        _pendingId = null;
        _pendingCount = 0;
        return current;
      }
      if (_pendingId == best.id) {
        _pendingCount++;
      } else {
        _pendingId = best.id;
        _pendingCount = 1;
      }
      if (_pendingCount >= stableProbes) {
        return _settle(best.id);
      }
      return current;
    }
    if (best != null) return _settle(best.id);
    return _settle(preferred);
  }

  String _chooseFailover(
    List<ServerProfile> candidates,
    String preferred,
    Map<String, ServerHealth> health,
  ) {
    final current = _exists(candidates, _currentId) ? _currentId! : null;
    final currentKnownUnhealthy =
        current != null &&
        health[current] != null &&
        !health[current]!.reachable;
    if (current == null || currentKnownUnhealthy) {
      final available = candidates
          .where((profile) => !_knownUnhealthy(health, profile.id))
          .toList();
      final pool = available.isNotEmpty ? available : candidates;
      return _settle(pool.first.id);
    }
    if (current == preferred) {
      _recoveryId = null;
      _recoveryCount = 0;
      return _stay(current);
    }
    final preferredReachable = health[preferred]?.reachable == true;
    if (!preferredReachable) {
      _recoveryId = null;
      _recoveryCount = 0;
      return _stay(current);
    }
    if (_recoveryId == preferred) {
      _recoveryCount++;
    } else {
      _recoveryId = preferred;
      _recoveryCount = 1;
    }
    if (_recoveryCount >= stableProbes) return _settle(preferred);
    return _stay(current);
  }

  static ServerProfile? _bestByLatency(
    List<ServerProfile> candidates,
    Map<String, ServerHealth> health,
  ) {
    ServerProfile? best;
    int? bestLatency;
    for (final profile in candidates) {
      final value = health[profile.id];
      if (value == null || !value.reachable || value.latencyMs == null) {
        continue;
      }
      if (bestLatency == null || value.latencyMs! < bestLatency) {
        best = profile;
        bestLatency = value.latencyMs;
      }
    }
    return best;
  }

  static bool _knownUnhealthy(Map<String, ServerHealth> health, String id) {
    final value = health[id];
    return value != null && !value.reachable;
  }

  static bool _exists(List<ServerProfile> profiles, String? id) =>
      id != null && profiles.any((profile) => profile.id == id);
}
