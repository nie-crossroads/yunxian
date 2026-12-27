import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'extra_preferences.dart';
import 'usage_controller.dart';

class MonthlyQuota {
  const MonthlyQuota(this.month, this.used, this.limitGB);
  final String month;
  final int used;
  final int limitGB;

  int get limit => limitGB * bytesPerGB;
  int get threshold {
    if (limit == 0) return 0;
    if (used >= limit) return 100;
    return used * 5 >= limit * 4 ? 80 : 0;
  }

  String get progress =>
      '${(used / bytesPerGB).toStringAsFixed(2)} / $limitGB GB';
}

final _monthClock = StreamProvider<DateTime>(
  (ref) => Stream.periodic(const Duration(minutes: 1), (_) => DateTime.now()),
);

final monthlyQuotaProvider = Provider<MonthlyQuota?>((ref) {
  final limit = ref.watch(extrasProvider.select((value) => value.quotaGB));
  if (limit == 0) return null;
  final usage = ref.watch(usageProvider);
  if (!usage.loaded || usage.retentionDays == 0) return null;
  // Refresh even if the client is idle at the month boundary.
  ref.watch(_monthClock);
  final now = DateTime.now();
  return MonthlyQuota(
    usage.ledger.todayKey(now).substring(0, 7),
    usage.ledger.quotaBytes(now: now),
    limit,
  );
});
