import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/server.dart';
import '../domain/server_selection.dart';
import 'server_ports.dart';

final serverCatalogProvider = Provider<ServerCatalog?>((ref) => null);
final serverProberProvider = Provider<ServerProber?>((ref) => null);
final initialServerSelectionProvider = Provider<ServerSelectionMode>(
  (ref) => ServerSelectionMode.manual,
);
final serverSelectionSaverProvider =
    Provider<void Function(ServerSelectionMode)>((ref) => (_) {});
final serverCoordinatorProvider =
    NotifierProvider<ServerCoordinator, ServerPoolState>(ServerCoordinator.new);

class ServerPoolState {
  const ServerPoolState({
    this.profiles = const [],
    this.mode = ServerSelectionMode.manual,
    this.health = const {},
    this.selectedId,
    this.loaded = false,
    this.probing = false,
    this.probingServerId,
    this.speedTesting = false,
    this.speedTestingServerId,
    this.speedTest,
    this.message,
  });

  final List<ServerProfile> profiles;
  final ServerSelectionMode mode;
  final Map<String, ServerHealth> health;
  final String? selectedId;
  final bool loaded;
  final bool probing;
  final String? probingServerId;
  final bool speedTesting;
  final String? speedTestingServerId;
  final SpeedTestResult? speedTest;
  final String? message;

  bool get busy => probing || speedTesting;
  bool get multiServer => profiles.length >= 2;
  String? get preferredId => profiles.isEmpty ? null : profiles.first.id;
  ServerProfile? get preferredProfile =>
      profiles.isEmpty ? null : profiles.first;

  ServerProfile? profileById(String? id) {
    if (id == null) return null;
    for (final profile in profiles) {
      if (profile.id == id) return profile;
    }
    return null;
  }

  ServerProfile? get selectedProfile =>
      profileById(selectedId) ?? preferredProfile;

  ServerHealth? healthFor(String id) => health[id];

  static const Object _keep = Object();

  ServerPoolState copyWith({
    List<ServerProfile>? profiles,
    ServerSelectionMode? mode,
    Map<String, ServerHealth>? health,
    Object? selectedId = _keep,
    bool? loaded,
    bool? probing,
    Object? probingServerId = _keep,
    bool? speedTesting,
    Object? speedTestingServerId = _keep,
    Object? speedTest = _keep,
    Object? message = _keep,
  }) => ServerPoolState(
    profiles: profiles ?? this.profiles,
    mode: mode ?? this.mode,
    health: health ?? this.health,
    selectedId: identical(selectedId, _keep)
        ? this.selectedId
        : selectedId as String?,
    loaded: loaded ?? this.loaded,
    probing: probing ?? this.probing,
    probingServerId: identical(probingServerId, _keep)
        ? this.probingServerId
        : probingServerId as String?,
    speedTesting: speedTesting ?? this.speedTesting,
    speedTestingServerId: identical(speedTestingServerId, _keep)
        ? this.speedTestingServerId
        : speedTestingServerId as String?,
    speedTest: identical(speedTest, _keep)
        ? this.speedTest
        : speedTest as SpeedTestResult?,
    message: identical(message, _keep) ? this.message : message as String?,
  );
}

class ServerCoordinator extends Notifier<ServerPoolState> {
  final ServerSelector _selector = ServerSelector();
  final ServerSelector _onlineSelector = ServerSelector();
  bool _disposed = false;
  Future<void>? _inFlight;

  @override
  ServerPoolState build() {
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    final mode = ref.read(initialServerSelectionProvider);
    if (ref.read(serverCatalogProvider) == null) {
      return ServerPoolState(mode: mode, loaded: true);
    }
    Future<void>.microtask(load);
    return ServerPoolState(mode: mode);
  }

  /// Guarantees the stored profiles have been read at least once, sharing an
  /// in-flight reload instead of starting a competing read that might finish
  /// after the caller already chose a server.
  Future<void> ensureLoaded() {
    if (_inFlight != null) return _inFlight!;
    if (state.loaded) return Future<void>.value();
    return load();
  }

  /// Reloads saved profiles. The first profile is the manually selected one.
  Future<void> load() {
    final running = _inFlight;
    if (running != null) return running;
    final future = _load();
    _inFlight = future;
    future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    }).ignore();
    return future;
  }

  Future<void> _load() async {
    final catalog = ref.read(serverCatalogProvider);
    if (catalog == null) {
      if (!_disposed) {
        state = state.copyWith(loaded: true);
      }
      return;
    }
    try {
      final profiles = await catalog.list();
      if (_disposed) return;
      final preferred = profiles.firstOrNull?.id;
      _selector.reset(preferred);
      state = state.copyWith(
        profiles: profiles,
        speedTest: null,
        health: const {},
        selectedId: preferred,
        message: null,
        loaded: true,
      );
    } catch (error) {
      if (_disposed) return;
      debugPrint('云弦读取服务器列表失败：$error');
      state = state.copyWith(loaded: true, message: '无法读取服务器资料，请检查本机数据目录。');
    }
  }

  void setMode(ServerSelectionMode mode) {
    if (state.mode == mode) return;
    ref.read(serverSelectionSaverProvider)(mode);
    final profiles = state.profiles;
    final preferred = profiles.isEmpty ? null : profiles.first.id;
    _selector.reset(preferred);
    final selected = profiles.isEmpty
        ? null
        : _selector.choose(
            profiles: profiles,
            mode: mode,
            preferredId: preferred,
            health: state.health,
            forceImmediate: true,
          );
    state = state.copyWith(mode: mode, selectedId: selected);
  }

  /// A fresh connection in auto mode prefers measured latency instead of the
  /// previous connected server.
  bool get needsProbeBeforeConnect =>
      state.mode == ServerSelectionMode.auto &&
      state.profiles.length >= 2 &&
      !state.health.values.any((health) => health.measured);

  String? chooseForNewConnection() {
    final profiles = state.profiles;
    if (profiles.isEmpty) return null;
    final preferred = profiles.first.id;
    // Reading a previous decision is not another successful probe.
    final current = _selector.currentId;
    if (state.mode != ServerSelectionMode.manual &&
        current != null &&
        state.health[current]?.reachable != false) {
      return current;
    }
    if (state.mode == ServerSelectionMode.manual) {
      _selector.reset(preferred);
    }
    final selected = _selector.choose(
      profiles: profiles,
      mode: state.mode,
      preferredId: preferred,
      health: state.health,
      forceImmediate:
          state.mode == ServerSelectionMode.auto && _selector.currentId == null,
    );
    if (!_disposed && selected != state.selectedId) {
      state = state.copyWith(selectedId: selected);
    }
    return selected;
  }

  /// Only auto and failover modes switch away from a failed server.
  bool get supportsAutomaticSwitch =>
      state.profiles.length >= 2 && state.mode != ServerSelectionMode.manual;

  void resetOnlineChecks() => _onlineSelector.reset();

  /// Collect a single complete round. Offline measurements never vote in
  /// online decisions. Only reportActivated publishes a confirmed switch.
  String? recordOnlineRound({
    required String activeId,
    required List<ServerProbeResult> results,
    required bool confirmedFailure,
  }) {
    if (_disposed || state.profileById(activeId) == null) return null;
    final health = _applyProbeResults(results, state.profiles);
    state = state.copyWith(health: health);
    if (!supportsAutomaticSwitch) return null;
    final fresh = {
      for (final result in results)
        if (health.containsKey(result.serverId))
          result.serverId: health[result.serverId]!,
    };
    if (!confirmedFailure && fresh[activeId]?.measured != true) {
      resetOnlineChecks();
      return null;
    }
    if (_onlineSelector.currentId != activeId) _onlineSelector.reset(activeId);
    final next = _onlineSelector.choose(
      profiles: state.profiles,
      mode: state.mode,
      preferredId: state.preferredId,
      health: fresh,
      exclude: confirmedFailure
          ? {
              for (final p in state.profiles)
                if (fresh[p.id]?.measured != true) p.id,
            }
          : const {},
    );
    if (next == activeId || fresh[next]?.measured != true) return null;
    return next;
  }

  String? selectAfterFailure({
    required String failedId,
    Set<String> excluded = const {},
  }) {
    final profiles = state.profiles;
    if (profiles.isEmpty) return null;
    final health = {
      ...state.health,
      failedId: ServerHealth(
        serverId: failedId,
        reachable: false,
        probedAt: DateTime.now(),
        detail: '连接失败',
      ),
    };
    final excludedNow = {...excluded, failedId};
    final previous = _selector.currentId;
    final forceImmediate =
        previous == null ||
        excludedNow.contains(previous) ||
        health[previous]?.reachable == false;
    final selected = _selector.choose(
      profiles: profiles,
      mode: state.mode,
      preferredId: profiles.first.id,
      health: health,
      exclude: excludedNow,
      forceImmediate: forceImmediate,
    );
    if (!_disposed) {
      state = state.copyWith(health: health, selectedId: selected);
    }
    return selected;
  }

  void reportActivated(String? serverId, int? latencyMs) {
    if (serverId == null || _disposed) return;
    if (!state.profiles.any((profile) => profile.id == serverId)) return;
    final previous = state.health[serverId];
    final health = {
      ...state.health,
      serverId: ServerHealth(
        serverId: serverId,
        reachable: true,
        latencyMs: latencyMs ?? previous?.latencyMs,
        probedAt: DateTime.now(),
      ),
    };
    _selector.reset(serverId);
    resetOnlineChecks();
    state = state.copyWith(health: health, selectedId: serverId, message: null);
  }

  void reportFailure(String serverId, {String? detail}) {
    if (_disposed) return;
    if (!state.profiles.any((profile) => profile.id == serverId)) return;
    final health = {
      ...state.health,
      serverId: ServerHealth(
        serverId: serverId,
        reachable: false,
        probedAt: DateTime.now(),
        detail: detail,
      ),
    };
    state = state.copyWith(health: health);
  }

  Future<void> probeAll({
    Duration timeout = const Duration(seconds: 6),
    bool forceImmediate = false,
  }) async {
    if (_disposed || state.busy || state.profiles.isEmpty) return;
    final prober = ref.read(serverProberProvider);
    if (prober == null) {
      state = state.copyWith(message: '当前环境未提供延迟测试组件。');
      return;
    }
    final profiles = state.profiles;
    state = state.copyWith(probing: true, probingServerId: null, message: null);
    try {
      final results = await prober.probeLatency(profiles, timeout: timeout);
      if (_disposed) return;
      final health = _applyProbeResults(results, profiles);
      final selected = _selector.choose(
        profiles: state.profiles,
        mode: state.mode,
        preferredId: state.preferredId,
        health: health,
        forceImmediate: forceImmediate,
      );
      state = state.copyWith(
        health: health,
        selectedId: selected,
        probing: false,
      );
    } catch (error) {
      if (_disposed) return;
      debugPrint('云弦延迟测试失败：$error');
      state = state.copyWith(probing: false, message: '延迟测试失败，请检查本机内核和网络。');
    }
  }

  /// A diagnostic must not influence the automatic selection counters.
  Future<ServerProbeResult?> diagnoseSelected({
    required bool Function() stillIdle,
  }) async {
    await ensureLoaded();
    if (_disposed || state.busy || !stillIdle()) return null;
    final profile = state.selectedProfile;
    final prober = ref.read(serverProberProvider);
    if (profile == null || prober == null) return null;
    state = state.copyWith(probing: true, probingServerId: profile.id);
    try {
      return (await prober.probeLatency([profile])).single;
    } finally {
      if (!_disposed) {
        state = state.copyWith(probing: false, probingServerId: null);
      }
    }
  }

  Future<void> probeOne(
    String serverId, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (_disposed || state.busy || state.profiles.isEmpty) return;
    final profile = state.profileById(serverId);
    if (profile == null) return;
    final prober = ref.read(serverProberProvider);
    if (prober == null) {
      state = state.copyWith(message: '当前环境未提供延迟测试组件。');
      return;
    }
    state = state.copyWith(
      probing: true,
      probingServerId: serverId,
      message: null,
    );
    try {
      final results = await prober.probeLatency([profile], timeout: timeout);
      if (_disposed) return;
      final health = _applyProbeResults(results, state.profiles);
      final selected = _selector.choose(
        profiles: state.profiles,
        mode: state.mode,
        preferredId: state.preferredId,
        health: health,
      );
      state = state.copyWith(
        health: health,
        selectedId: selected,
        probing: false,
        probingServerId: null,
      );
    } catch (error) {
      if (_disposed) return;
      debugPrint('云弦延迟测试失败：$error');
      state = state.copyWith(
        probing: false,
        probingServerId: null,
        message: '延迟测试失败，请检查本机内核和网络。',
      );
    }
  }

  Map<String, ServerHealth> _applyProbeResults(
    List<ServerProbeResult> results,
    List<ServerProfile> profiles,
  ) {
    final now = DateTime.now();
    final health = {...state.health};
    for (final result in results) {
      if (!profiles.any((profile) => profile.id == result.serverId)) continue;
      health[result.serverId] = ServerHealth(
        serverId: result.serverId,
        reachable: result.reachable,
        latencyMs: result.reachable ? result.latencyMs : null,
        probedAt: now,
        detail: result.detail,
      );
    }
    return health;
  }

  Future<void> runSpeedTest(
    String serverId, {
    int maxBytes = defaultSpeedTestMaxBytes,
    Duration maxDuration = defaultSpeedTestMaxDuration,
  }) async {
    if (_disposed || state.speedTesting || state.probing) return;
    final profile = state.profileById(serverId);
    if (profile == null) return;
    final prober = ref.read(serverProberProvider);
    if (prober == null) {
      state = state.copyWith(message: '当前环境未提供测速组件。');
      return;
    }
    state = state.copyWith(
      speedTesting: true,
      speedTestingServerId: serverId,
      message: null,
    );
    SpeedTestResult result;
    try {
      result = await prober.speedTest(
        profile,
        maxBytes: maxBytes,
        maxDuration: maxDuration,
      );
    } catch (error) {
      debugPrint('云弦限量测速失败：$error');
      result = SpeedTestResult.failure(serverId, '测速失败，请检查服务器可用性和网络。');
    }
    if (_disposed) return;
    state = state.copyWith(
      speedTesting: false,
      speedTestingServerId: null,
      speedTest: result,
      message: result.ok ? null : result.detail,
    );
  }

  void clearMessage() {
    if (_disposed || state.message == null) return;
    state = state.copyWith(message: null);
  }
}
