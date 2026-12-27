import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/usage.dart';
import '../infrastructure/storage/usage_store.dart';
import 'engine.dart';
import 'extra_preferences.dart';

final usageStoreProvider = Provider<UsageStore?>((ref) => null);
final initialRetentionProvider = Provider<int>((ref) => 30);

final usageProvider = NotifierProvider<UsageController, UsageUiState>(
  UsageController.new,
);

class UsageUiState {
  const UsageUiState({
    required this.ledger,
    this.connections = const [],
    this.retentionDays = 30,
    this.loaded = true,
    this.revision = 0,
    this.error,
    this.notice,
  });

  final UsageLedger ledger;
  final List<ActiveConnection> connections;
  final int retentionDays;
  final bool loaded;
  final int revision;
  final String? error;
  final String? notice;

  UsageUiState copyWith({
    UsageLedger? ledger,
    List<ActiveConnection>? connections,
    int? retentionDays,
    bool? loaded,
    int? revision,
    Object? error = _keep,
    Object? notice = _keep,
  }) => UsageUiState(
    ledger: ledger ?? this.ledger,
    connections: connections ?? this.connections,
    retentionDays: retentionDays ?? this.retentionDays,
    loaded: loaded ?? this.loaded,
    revision: revision ?? this.revision,
    error: identical(error, _keep) ? this.error : error as String?,
    notice: identical(notice, _keep) ? this.notice : notice as String?,
  );

  static const Object _keep = Object();
}

class UsageController extends Notifier<UsageUiState> {
  UsageStore? _store;
  Timer? _saveTimer;
  Future<void> _saving = Future.value();
  Future<void> _loading = Future.value();
  bool _dirty = false;
  bool _replaceBackup = false;
  bool _disposed = false;
  int _epoch = 0;
  String? _retentionDate;

  @override
  UsageUiState build() {
    _disposed = false;
    _epoch++;
    _saveTimer?.cancel();
    _saveTimer = null;
    _dirty = false;
    _replaceBackup = false;
    _retentionDate = null;
    // A real zero retention clears stored history. On a preferences error
    // keep reporting live traffic without touching either ledger generation.
    final paused = ref.watch(preferencesUnavailableProvider);
    _store = paused ? null : ref.watch(usageStoreProvider);
    final retention = paused
        ? 0
        : _normalizeRetention(ref.watch(initialRetentionProvider));
    final ledger = UsageLedger(retentionDays: retention)
      ..trackQuota = ref.read(extrasProvider).quotaGB > 0;
    ref.listen(extrasProvider.select((options) => options.quotaGB > 0), (
      _,
      enabled,
    ) {
      state.ledger.trackQuota = enabled;
      if (!enabled) {
        state.ledger.resetCarry();
        _replaceBackup = true;
        _markDirty();
      }
    });
    if (_store != null) {
      _loading = _load(_store!, ledger, _epoch);
    } else {
      _loading = Future.value();
    }
    ref.onDispose(() {
      _disposed = true;
      _saveTimer?.cancel();
    });
    return UsageUiState(
      ledger: ledger,
      retentionDays: retention,
      loaded: _store == null,
    );
  }

  static int _normalizeRetention(int value) =>
      value == 0 || value == 90 ? value : 30;

  /// Resolves once the persisted history (if any) has been read.
  Future<void> get ready => _loading;

  Future<void> _load(UsageStore store, UsageLedger initial, int epoch) async {
    try {
      final loaded = await store.load(
        retentionDays: initial.retentionDays,
        trackQuota: initial.trackQuota,
      );
      if (_disposed || epoch != _epoch) return;
      // Keep samples that arrived while the file was being read.
      if (identical(state.ledger, initial)) {
        if (initial.days.isNotEmpty) {
          for (final day in initial.days.values) {
            final target = loaded.days[day.date];
            if (target == null) {
              loaded.days[day.date] = day;
            } else {
              target.rxBytes += day.rxBytes;
              target.txBytes += day.txBytes;
              for (final app in day.apps.entries) {
                final existing = target.apps.putIfAbsent(app.key, AppUsage.new);
                existing.rxBytes += app.value.rxBytes;
                existing.txBytes += app.value.txBytes;
              }
            }
          }
        }
        loaded.trackQuota = initial.trackQuota;
        if (!loaded.trackQuota) loaded.resetCarry();
        loaded.mergeStreamsFrom(initial);
        state = state.copyWith(ledger: loaded, loaded: true);
      }
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      state = state.copyWith(loaded: true, error: '读取本机统计失败，本次运行仍会显示实时流量。');
    }
  }

  void beginStream(String streamId) {
    final ledger = state.ledger;
    if (ledger.activeStreamId == streamId) return;
    ledger.beginStream(streamId);
    state = state.copyWith(connections: const [], revision: state.revision + 1);
  }

  /// Session totals and history must accept the same samples, including
  /// when history retention is disabled.
  bool recordTraffic(EngineTrafficEvent event) {
    final timestamp = event.sampledAt;
    final start = event.startedAt;
    if (event.streamId.isEmpty || timestamp == null || start == null) {
      state = state.copyWith(
        connections: event.connections,
        revision: state.revision + 1,
      );
      return true;
    }
    final result = state.ledger.record(
      streamId: event.streamId,
      sequence: event.sequence,
      startUtc: start,
      endUtc: timestamp,
      rxBytes: event.rxDelta,
      txBytes: event.txDelta,
      appDeltas: event.appDeltas,
    );
    if (!result.accepted) return false;
    if (state.retentionDays > 0) {
      final today = state.ledger.todayKey();
      if (_retentionDate != today) {
        _retentionDate = today;
        _replaceBackup |= state.ledger
            .setRetentionDays(state.retentionDays)
            .isNotEmpty;
      }
      _markDirty();
    }
    state = state.copyWith(
      connections: event.connections,
      revision: state.revision + 1,
    );
    return true;
  }

  void clearConnections() {
    state.ledger.endStream();
    state = state.copyWith(connections: const [], revision: state.revision + 1);
    unawaited(flush());
  }

  /// Dates that would be removed if retention changed to [days]; includes all
  /// days when [days] is zero.
  List<String> previewRetentionChange(int days) {
    final ledger = state.ledger;
    if (days <= 0) return ledger.days.keys.toList()..sort();
    return ledger.previewPurge(days);
  }

  Future<void> setRetention(int days, {DateTime? now}) async {
    if (!state.loaded) await ready;
    if (_disposed) return;
    final retention = _normalizeRetention(days);
    final previous = state.retentionDays;
    state.ledger.setRetentionDays(retention, now: now);
    _replaceBackup |= retention < previous;
    _dirty = true;
    state = state.copyWith(
      retentionDays: retention,
      revision: state.revision + 1,
      notice: retention == 0 ? '已设为不保留历史，实时流量仍会显示。' : '统计保留时间已设为 $retention 天。',
      error: null,
    );
    await flush();
  }

  Future<void> clearHistory() async {
    if (!state.loaded) await ready;
    if (_disposed) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    _dirty = false;
    _replaceBackup = false;
    _epoch++;
    state.ledger.clear();
    final store = _store;
    state = state.copyWith(
      revision: state.revision + 1,
      notice: null,
      error: null,
    );
    final clear = _saving.then((_) => store?.clearAll());
    _saving = clear.then<void>((_) {}, onError: (Object _) {});
    try {
      await clear;
      if (_disposed) return;
      state = state.copyWith(
        revision: state.revision + 1,
        notice: '历史流量已清除。',
        error: null,
      );
    } catch (_) {
      if (_disposed) return;
      state = state.copyWith(
        revision: state.revision + 1,
        error: '清除历史文件失败，请关闭占用后重试。',
      );
    }
  }

  void _markDirty() {
    _dirty = true;
    if (_store == null) return;
    _saveTimer ??= Timer(const Duration(seconds: 2), () {
      _saveTimer = null;
      unawaited(flush());
    });
  }

  Future<void> flush() async {
    if (!state.loaded) await ready;
    if (_disposed) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    if (_dirty && _store != null) {
      _dirty = false;
      final epoch = _epoch;
      _saving = _saving.then((_) => _persist(epoch));
    }
    await _saving;
  }

  Future<void> _persist(int epoch) async {
    final store = _store;
    if (store == null || _disposed || epoch != _epoch) return;
    final replaceBackup = _replaceBackup;
    _replaceBackup = false;
    try {
      await store.save(state.ledger, replaceBackup: replaceBackup);
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      _dirty = true;
      _replaceBackup |= replaceBackup;
      state = state.copyWith(error: '保存本机统计失败，将在下次采样后重试。');
    }
  }

  Future<void> shutdown() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    state.ledger.endStream();
    await flush();
  }
}
