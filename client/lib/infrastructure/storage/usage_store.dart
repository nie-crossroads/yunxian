import 'dart:io';

import '../../domain/usage.dart';

/// Persists aggregated usage as versioned JSON using atomic replace and a
/// last-good backup. Only daily aggregates and per-app totals are stored;
/// individual connections never reach disk.
class UsageStore {
  UsageStore(this.file);

  final File file;
  File get _backup => File('${file.path}.bak');
  File get _temp => File('${file.path}.tmp');

  Future<UsageLedger> load({
    int retentionDays = 30,
    bool trackQuota = false,
    Duration Function(DateTime utc)? offsetOf,
  }) async {
    UsageLedger? ledger;
    for (final candidate in [file, _backup]) {
      if (!await candidate.exists()) continue;
      try {
        final text = await candidate.readAsString();
        if (text.trim().isEmpty) continue;
        ledger = UsageLedger.decode(
          text,
          retentionDays: retentionDays,
          offsetOf: offsetOf,
        );
        break;
      } catch (_) {
        continue;
      }
    }
    ledger ??= UsageLedger(retentionDays: retentionDays, offsetOf: offsetOf);
    final dropCarry = ledger.trackQuota && !trackQuota;
    ledger.trackQuota = trackQuota;
    final removed = ledger.setRetentionDays(retentionDays);
    if (retentionDays == 0) {
      await clearAll();
    } else if (removed.isNotEmpty || dropCarry) {
      await save(ledger, replaceBackup: true);
    } else if (await _backup.exists()) {
      final backup = await _readBackup(retentionDays, offsetOf);
      if (backup != null && backup.previewPurge(retentionDays).isNotEmpty) {
        await _backup.delete();
      }
    }
    return ledger;
  }

  Future<UsageLedger?> _readBackup(
    int retentionDays,
    Duration Function(DateTime utc)? offsetOf,
  ) async {
    try {
      return UsageLedger.decode(
        await _backup.readAsString(),
        retentionDays: retentionDays,
        offsetOf: offsetOf,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save(UsageLedger ledger, {bool replaceBackup = false}) async {
    if (ledger.retentionDays == 0) {
      await clearAll();
      return;
    }
    final content = ledger.encode();
    await file.parent.create(recursive: true);
    if (replaceBackup) {
      if (await _backup.exists()) await _backup.delete();
    } else if (await file.exists()) {
      try {
        UsageLedger.decode(await file.readAsString());
        await file.copy(_backup.path);
      } catch (_) {}
    }
    await _temp.writeAsString(content, flush: true);
    await _temp.rename(file.path);
  }

  /// Removes the live history and every recoverable copy so a restart cannot
  /// bring cleared records back.
  Future<void> clearAll() async {
    FileSystemException? failure;
    for (final target in [_backup, _temp, file]) {
      try {
        if (await target.exists()) await target.delete();
      } on FileSystemException catch (error) {
        failure ??= error;
      }
    }
    if (failure != null) throw failure;
  }
}
