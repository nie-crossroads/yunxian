import 'dart:convert';
import 'dart:math' as math;

/// Per-app bytes reported by the kernel. Kept as a delta so the ledger can
/// attribute it to one or more local dates.
class AppTrafficDelta {
  const AppTrafficDelta({
    required this.app,
    required this.rxBytes,
    required this.txBytes,
  });

  final String app;
  final int rxBytes;
  final int txBytes;
}

/// Live connection row shown on the traffic page. Never persisted.
class ActiveConnection {
  const ActiveConnection({
    required this.id,
    required this.app,
    required this.host,
    required this.destination,
    required this.network,
    required this.rule,
    required this.outbound,
    required this.uploadBytes,
    required this.downloadBytes,
    this.rulePayload,
  });

  final String id;
  final String app;
  final String host;
  final String destination;
  final String network;
  final String rule;

  /// Last chain element, e.g. `DIRECT`, `REJECT` or `YUNXIAN-EXIT`.
  final String outbound;
  final String? rulePayload;
  final int uploadBytes;
  final int downloadBytes;

  String get targetLabel {
    if (host.isNotEmpty) return host;
    if (destination.isNotEmpty) return destination;
    return '未知目标';
  }

  String get reasonLabel {
    final payload = rulePayload;
    return payload == null || payload.isEmpty ? rule : '$rule,$payload';
  }
}

class UsageDay {
  UsageDay({
    required this.date,
    this.rxBytes = 0,
    this.txBytes = 0,
    Map<String, AppUsage>? apps,
  }) : apps = apps ?? <String, AppUsage>{};

  final String date;
  int rxBytes;
  int txBytes;
  final Map<String, AppUsage> apps;

  int get totalBytes => rxBytes + txBytes;

  bool get isEmpty => rxBytes == 0 && txBytes == 0 && apps.isEmpty;

  Map<String, Object?> toJson() => {
    'rx': rxBytes,
    'tx': txBytes,
    if (apps.isNotEmpty)
      'apps': {
        for (final entry in apps.entries) entry.key: entry.value.toJson(),
      },
  };

  factory UsageDay.fromJson(String date, Map<String, Object?> json) {
    final apps = <String, AppUsage>{};
    final rawApps = json['apps'];
    if (rawApps is Map) {
      for (final entry in rawApps.entries) {
        apps['${entry.key}'] = AppUsage.fromJson(
          Map<String, Object?>.from(entry.value as Map),
        );
      }
    }
    return UsageDay(
      date: date,
      rxBytes: math.max(0, (json['rx'] as num?)?.toInt() ?? 0),
      txBytes: math.max(0, (json['tx'] as num?)?.toInt() ?? 0),
      apps: apps,
    );
  }
}

class AppUsage {
  AppUsage({this.rxBytes = 0, this.txBytes = 0});

  int rxBytes;
  int txBytes;

  int get totalBytes => rxBytes + txBytes;

  Map<String, Object?> toJson() => {'rx': rxBytes, 'tx': txBytes};

  factory AppUsage.fromJson(Map<String, Object?> json) => AppUsage(
    rxBytes: math.max(0, (json['rx'] as num?)?.toInt() ?? 0),
    txBytes: math.max(0, (json['tx'] as num?)?.toInt() ?? 0),
  );
}

/// A zero-filled day used by charts and totals.
class UsageDayTotal {
  const UsageDayTotal({
    required this.date,
    required this.rxBytes,
    required this.txBytes,
  });

  final String date;
  final int rxBytes;
  final int txBytes;

  int get totalBytes => rxBytes + txBytes;

  DateTime get localDate {
    final parts = date.split('-');
    return DateTime(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    );
  }
}

class AppRankingEntry {
  const AppRankingEntry(this.app, this.rxBytes, this.txBytes);
  final String app;
  final int rxBytes;
  final int txBytes;
  int get totalBytes => rxBytes + txBytes;
}

class UsageTotals {
  const UsageTotals({this.rxBytes = 0, this.txBytes = 0});
  final int rxBytes;
  final int txBytes;
  int get totalBytes => rxBytes + txBytes;
}

class UsageIngestResult {
  const UsageIngestResult({
    required this.accepted,
    this.duplicate = false,
    this.reason,
  });

  final bool accepted;
  final bool duplicate;
  final String? reason;
}

/// Pure-Dart usage aggregator. Every accepted sample is attributed to local
/// dates (splitting at local midnight if a sample crosses it), deduplicated by
/// stream+sequence and validated so totals never become negative.
class UsageLedger {
  UsageLedger({
    this.retentionDays = 30,
    Map<String, UsageDay>? days,
    Map<String, int>? streams,
    Duration Function(DateTime utc)? offsetOf,
  }) : days = days ?? {},
       _streams = streams ?? {},
       _offsetOf = offsetOf ?? ((utc) => utc.toLocal().timeZoneOffset);

  final Map<String, UsageDay> days;
  final Map<String, int> _streams;
  final Duration Function(DateTime utc) _offsetOf;
  int retentionDays;
  String? activeStreamId;

  // A 30-day history may expire the first day of a 31-day month.
  // Carry only the count, never an expired day's application records.
  bool trackQuota = false;
  String? _carryMonth;
  int _carryBytes = 0;

  int quotaBytes({DateTime? now}) {
    final month = todayKey(now).substring(0, 7);
    return monthTotals(now: now).totalBytes +
        (month == _carryMonth ? _carryBytes : 0);
  }

  void resetCarry() {
    _carryMonth = null;
    _carryBytes = 0;
  }

  static const int maxTrackedStreams = 48;

  /// Starts a new kernel sample stream. Samples from older streams are ignored.
  void beginStream(String streamId) {
    if (activeStreamId == streamId) return;
    activeStreamId = streamId;
    _rememberSequence(streamId, _streams[streamId] ?? 0);
  }

  void mergeStreamsFrom(UsageLedger pending) {
    for (final entry in pending._streams.entries) {
      _rememberSequence(
        entry.key,
        math.max(entry.value, _streams[entry.key] ?? 0),
      );
    }
    activeStreamId = pending.activeStreamId;
  }

  void _rememberSequence(String streamId, int sequence) {
    _streams.remove(streamId);
    _streams[streamId] = sequence;
    while (_streams.length > maxTrackedStreams) {
      _streams.remove(_streams.keys.first);
    }
  }

  void endStream() {
    activeStreamId = null;
  }

  int? lastSequence(String streamId) => _streams[streamId];

  String dateKeyFor(DateTime utc) {
    final offset = _offsetOf(utc.toUtc());
    final local = DateTime.fromMillisecondsSinceEpoch(
      utc.millisecondsSinceEpoch + offset.inMilliseconds,
      isUtc: true,
    );
    return _formatDate(local);
  }

  String todayKey([DateTime? now]) =>
      dateKeyFor((now ?? DateTime.now()).toUtc());

  UsageIngestResult record({
    required String streamId,
    required int sequence,
    required DateTime startUtc,
    required DateTime endUtc,
    required int rxBytes,
    required int txBytes,
    List<AppTrafficDelta> appDeltas = const [],
  }) {
    if (activeStreamId == null) {
      beginStream(streamId);
    }
    if (streamId != activeStreamId) {
      return const UsageIngestResult(accepted: false, reason: 'stale_stream');
    }
    final last = _streams[streamId] ?? 0;
    if (sequence <= last) {
      return const UsageIngestResult(
        accepted: false,
        duplicate: true,
        reason: 'duplicate',
      );
    }
    _streams[streamId] = sequence;
    if (retentionDays <= 0) {
      return const UsageIngestResult(accepted: true, reason: 'not_retained');
    }
    final rx = math.max(0, rxBytes);
    final tx = math.max(0, txBytes);
    final remainingApps = _clampApps(
      [
        for (final delta in appDeltas)
          AppTrafficDelta(
            app: delta.app.isEmpty ? '未识别应用' : delta.app,
            rxBytes: math.max(0, delta.rxBytes),
            txBytes: math.max(0, delta.txBytes),
          ),
      ],
      rx,
      tx,
    );
    if (rx == 0 &&
        tx == 0 &&
        remainingApps.every((a) => a.rxBytes == 0 && a.txBytes == 0)) {
      return const UsageIngestResult(accepted: true);
    }
    var start = startUtc.toUtc();
    var end = endUtc.toUtc();
    if (!end.isAfter(start)) end = start.add(const Duration(milliseconds: 1));
    final segments = _splitInterval(start, end);
    var remainingRx = rx;
    var remainingTx = tx;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      final isLast = i == segments.length - 1;
      final segRx = isLast
          ? remainingRx
          : (rx * segment.weight).round().clamp(0, remainingRx);
      final segTx = isLast
          ? remainingTx
          : (tx * segment.weight).round().clamp(0, remainingTx);
      final day = days.putIfAbsent(
        segment.date,
        () => UsageDay(date: segment.date),
      );
      day.rxBytes += segRx;
      day.txBytes += segTx;
      var cumulativeRx = 0;
      var cumulativeTx = 0;
      var attributedRx = 0;
      var attributedTx = 0;
      for (var appIndex = 0; appIndex < remainingApps.length; appIndex++) {
        final app = remainingApps[appIndex];
        cumulativeRx += app.rxBytes;
        cumulativeTx += app.txBytes;
        final nextRx = _portion(cumulativeRx, segRx, remainingRx);
        final nextTx = _portion(cumulativeTx, segTx, remainingTx);
        final addedRx = nextRx - attributedRx;
        final addedTx = nextTx - attributedTx;
        attributedRx = nextRx;
        attributedTx = nextTx;
        if (addedRx == 0 && addedTx == 0) continue;
        remainingApps[appIndex] = AppTrafficDelta(
          app: app.app,
          rxBytes: app.rxBytes - addedRx,
          txBytes: app.txBytes - addedTx,
        );
        final entry = day.apps.putIfAbsent(app.app, AppUsage.new);
        entry.rxBytes += addedRx;
        entry.txBytes += addedTx;
      }
      remainingRx -= segRx;
      remainingTx -= segTx;
    }
    return const UsageIngestResult(accepted: true);
  }

  /// Keeps per-app attribution inside the sample total. When kernel totals and
  /// connection counters disagree slightly, scale app deltas down instead of
  /// letting app sums exceed the overall total.
  List<AppTrafficDelta> _clampApps(
    List<AppTrafficDelta> apps,
    int totalRx,
    int totalTx,
  ) {
    if (apps.isEmpty) return const [];
    final sumRx = apps.fold<int>(0, (sum, app) => sum + app.rxBytes);
    final sumTx = apps.fold<int>(0, (sum, app) => sum + app.txBytes);
    if (sumRx <= totalRx && sumTx <= totalTx) return apps;
    final rxScale = sumRx > totalRx ? totalRx / sumRx : 1.0;
    final txScale = sumTx > totalTx ? totalTx / sumTx : 1.0;
    final result = <AppTrafficDelta>[];
    var remRx = totalRx;
    var remTx = totalTx;
    for (final app in apps) {
      final rx = (app.rxBytes * rxScale).floor().clamp(0, remRx);
      final tx = (app.txBytes * txScale).floor().clamp(0, remTx);
      remRx -= rx;
      remTx -= tx;
      if (rx == 0 && tx == 0) continue;
      result.add(AppTrafficDelta(app: app.app, rxBytes: rx, txBytes: tx));
    }
    return result;
  }

  static int _portion(int bytes, int segment, int remaining) =>
      segment == remaining ? bytes : (bytes / remaining * segment).round();

  List<_Segment> _splitInterval(DateTime start, DateTime end) {
    final segments = <_Segment>[];
    final totalMs = end.millisecondsSinceEpoch - start.millisecondsSinceEpoch;
    if (totalMs <= 0) {
      return [_Segment(dateKeyFor(start), 1)];
    }
    var cursor = start.millisecondsSinceEpoch;
    final endMs = end.millisecondsSinceEpoch;
    var guard = 0;
    while (cursor < endMs && guard++ < 512) {
      final utc = DateTime.fromMillisecondsSinceEpoch(cursor, isUtc: true);
      final offset = _offsetOf(utc);
      final local = DateTime.fromMillisecondsSinceEpoch(
        cursor + offset.inMilliseconds,
        isUtc: true,
      );
      final nextLocalMidnight = DateTime.utc(
        local.year,
        local.month,
        local.day + 1,
      );
      final estimate = nextLocalMidnight.subtract(offset);
      var boundary = nextLocalMidnight
          .subtract(_offsetOf(estimate))
          .millisecondsSinceEpoch;
      if (boundary <= cursor) boundary = endMs;
      final segEnd = math.min(endMs, boundary);
      segments.add(_Segment(_formatDate(local), (segEnd - cursor) / totalMs));
      cursor = segEnd;
    }
    if (segments.isEmpty) {
      segments.add(_Segment(dateKeyFor(start), 1));
    }
    return segments;
  }

  static String _formatDate(DateTime local) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-${two(local.day)}';
  }

  /// Days that [setRetention] would remove if shortened to [days]. Empty for 0
  /// means "no history retained" is handled separately by the caller.
  List<String> previewPurge(int keepDays, {DateTime? now}) {
    if (keepDays <= 0) return days.keys.toList()..sort();
    final cutoff = cutoffDate(keepDays, now ?? DateTime.now());
    final removed = [
      for (final key in days.keys)
        if (key.compareTo(cutoff) < 0) key,
    ]..sort();
    return removed;
  }

  String cutoffDate(int days, DateTime now) {
    final key = todayKey(now);
    final parts = key.split('-');
    final todayUtc = DateTime.utc(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    );
    final cutoff = todayUtc.subtract(Duration(days: math.max(0, days - 1)));
    return _formatDate(cutoff);
  }

  /// Applies a new retention preference, purging expired local dates.
  List<String> setRetentionDays(int keepDays, {DateTime? now}) {
    final removed = previewPurge(keepDays, now: now);
    retentionDays = keepDays;
    if (keepDays <= 0) {
      clear();
      return removed;
    }
    final month = todayKey(now).substring(0, 7);
    if (!trackQuota || _carryMonth != month) resetCarry();
    for (final key in removed) {
      final day = days.remove(key);
      if (trackQuota && key.startsWith('$month-') && day != null) {
        _carryMonth = month;
        _carryBytes += day.totalBytes;
      }
    }
    return removed;
  }

  void applyRetention({DateTime? now}) {
    setRetentionDays(retentionDays, now: now);
  }

  void clear() {
    resetCarry();
    days.clear();
  }

  List<UsageDayTotal> series(int count, {DateTime? now}) {
    final key = todayKey(now);
    final parts = key.split('-');
    final todayUtc = DateTime.utc(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    );
    final out = <UsageDayTotal>[];
    for (var i = count - 1; i >= 0; i--) {
      final date = _formatDate(todayUtc.subtract(Duration(days: i)));
      final day = days[date];
      out.add(
        UsageDayTotal(
          date: date,
          rxBytes: day?.rxBytes ?? 0,
          txBytes: day?.txBytes ?? 0,
        ),
      );
    }
    return out;
  }

  UsageDayTotal totalForRange(List<String> dates) {
    var rx = 0;
    var tx = 0;
    for (final date in dates) {
      final day = days[date];
      if (day == null) continue;
      rx += day.rxBytes;
      tx += day.txBytes;
    }
    return UsageDayTotal(date: 'range', rxBytes: rx, txBytes: tx);
  }

  UsageTotals totalsForDates(Iterable<String> dates) {
    var rx = 0;
    var tx = 0;
    for (final date in dates) {
      final day = days[date];
      if (day == null) continue;
      rx += day.rxBytes;
      tx += day.txBytes;
    }
    return UsageTotals(rxBytes: rx, txBytes: tx);
  }

  UsageTotals weekTotals({DateTime? now}) {
    final dates = series(7, now: now).map((d) => d.date);
    return totalsForDates(dates);
  }

  UsageTotals monthTotals({DateTime? now}) {
    final key = todayKey(now);
    final parts = key.split('-');
    final year = int.parse(parts[0]);
    final month = int.parse(parts[1]);
    final lastDay = int.parse(parts[2]);
    final dates = [
      for (var day = 1; day <= lastDay; day++)
        _formatDate(DateTime.utc(year, month, day)),
    ];
    return totalsForDates(dates);
  }

  UsageTotals dayTotals(String date) {
    final day = days[date];
    return UsageTotals(rxBytes: day?.rxBytes ?? 0, txBytes: day?.txBytes ?? 0);
  }

  /// App ranking for one date, or aggregated across [dates] when provided.
  List<AppRankingEntry> appRanking({String? date, Iterable<String>? dates}) {
    final totals = <String, AppUsage>{};
    final keys = date != null ? [date] : (dates ?? days.keys);
    for (final key in keys) {
      final day = days[key];
      if (day == null) continue;
      for (final entry in day.apps.entries) {
        final target = totals.putIfAbsent(entry.key, AppUsage.new);
        target.rxBytes += entry.value.rxBytes;
        target.txBytes += entry.value.txBytes;
      }
    }
    final list =
        [
          for (final entry in totals.entries)
            AppRankingEntry(
              entry.key,
              entry.value.rxBytes,
              entry.value.txBytes,
            ),
        ]..sort((a, b) {
          final byTotal = b.totalBytes.compareTo(a.totalBytes);
          return byTotal != 0 ? byTotal : a.app.compareTo(b.app);
        });
    return list;
  }

  Map<String, Object?> toJson() => {
    'schema': 1,
    'days': {
      for (final key in days.keys.toList()..sort()) key: days[key]!.toJson(),
    },
    if (trackQuota && _carryMonth != null)
      'quotaCarry': {'month': _carryMonth, 'bytes': _carryBytes},
    'streams': _streams,
  };

  String encode() => const JsonEncoder.withIndent('  ').convert(toJson());

  static UsageLedger decode(
    String text, {
    int retentionDays = 30,
    Duration Function(DateTime)? offsetOf,
  }) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) throw const FormatException('统计文件格式无效');
    final schema = decoded['schema'];
    if (schema != null && schema != 1) {
      throw FormatException('不支持的统计文件版本：$schema');
    }
    final days = <String, UsageDay>{};
    final rawDays = decoded['days'];
    if (rawDays is Map) {
      for (final entry in rawDays.entries) {
        final key = '${entry.key}';
        if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(key)) continue;
        days[key] = UsageDay.fromJson(
          key,
          Map<String, Object?>.from(entry.value as Map),
        );
      }
    }
    final streams = <String, int>{};
    final rawStreams = decoded['streams'];
    if (rawStreams is Map) {
      for (final entry in rawStreams.entries) {
        streams['${entry.key}'] = (entry.value as num?)?.toInt() ?? 0;
      }
    }
    final ledger = UsageLedger(
      retentionDays: retentionDays,
      days: days,
      streams: streams,
      offsetOf: offsetOf,
    );
    final carry = decoded['quotaCarry'];
    if (carry is Map && carry['month'] is String && carry['bytes'] is int) {
      ledger._carryMonth = carry['month'] as String;
      ledger._carryBytes = math.max(0, carry['bytes'] as int);
      ledger.trackQuota = true;
    }
    return ledger;
  }
}

class _Segment {
  const _Segment(this.date, this.weight);
  final String date;
  final double weight;
}
