import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/engine.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/domain/usage.dart';
import 'package:yunxian/infrastructure/storage/usage_store.dart';

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Ignore transient Windows handles.
    }
  });
  return dir;
}

UsageLedger _fixedLedger({int retention = 30}) => UsageLedger(
  retentionDays: retention,
  offsetOf: (_) => const Duration(hours: 8),
);

class _PausedUsageStore extends UsageStore {
  _PausedUsageStore(super.file);

  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> save(UsageLedger ledger, {bool replaceBackup = false}) async {
    started.complete();
    await release.future;
    await super.save(ledger, replaceBackup: replaceBackup);
  }
}

EngineTrafficEvent _event({
  required String streamId,
  required int sequence,
  required DateTime start,
  required DateTime end,
  required int rxDelta,
  required int txDelta,
  List<AppTrafficDelta> apps = const [],
  List<ActiveConnection> connections = const [],
}) => EngineTrafficEvent(
  sessionId: 1,
  revision: 1,
  traffic: TrafficSnapshot(rxTotal: rxDelta, txTotal: txDelta),
  streamId: streamId,
  sequence: sequence,
  startedAt: start,
  sampledAt: end,
  rxDelta: rxDelta,
  txDelta: txDelta,
  appDeltas: apps,
  connections: connections,
);

void main() {
  group('T13 使用量账本', () {
    test('采样按日累计、应用明细一致、重复序号被忽略、负数被钳制', () {
      final ledger = _fixedLedger()..beginStream('s1');
      final t0 = DateTime.utc(2026, 12, 25, 2);
      final t1 = t0.add(const Duration(seconds: 1));
      final first = ledger.record(
        streamId: 's1',
        sequence: 1,
        startUtc: t0,
        endUtc: t1,
        rxBytes: 1200,
        txBytes: 300,
        appDeltas: const [
          AppTrafficDelta(app: 'chrome.exe', rxBytes: 1000, txBytes: 100),
          AppTrafficDelta(app: 'code.exe', rxBytes: 200, txBytes: 200),
        ],
      );
      expect(first.accepted, isTrue);

      // Duplicate delivery of the same sequence is ignored.
      final duplicate = ledger.record(
        streamId: 's1',
        sequence: 1,
        startUtc: t0,
        endUtc: t1,
        rxBytes: 1200,
        txBytes: 300,
      );
      expect(duplicate.accepted, isFalse);
      expect(duplicate.duplicate, isTrue);

      // Negative deltas are clamped to zero instead of reducing totals.
      ledger.record(
        streamId: 's1',
        sequence: 2,
        startUtc: t1,
        endUtc: t1.add(const Duration(seconds: 1)),
        rxBytes: -500,
        txBytes: 100,
        appDeltas: const [
          AppTrafficDelta(app: 'chrome.exe', rxBytes: 80, txBytes: 100),
        ],
      );
      final key = ledger.dateKeyFor(t1);
      expect(ledger.dayTotals(key).rxBytes, 1200);
      expect(ledger.dayTotals(key).txBytes, 400);
      final ranking = ledger.appRanking(date: key);
      expect(ranking.map((e) => e.app).toList(), ['chrome.exe', 'code.exe']);
      expect(ranking.first.txBytes, 200);
      expect(
        ranking.fold<int>(0, (sum, e) => sum + e.rxBytes),
        lessThanOrEqualTo(ledger.dayTotals(key).rxBytes),
      );

      // Stale stream and older sequence are rejected.
      final stale = ledger.record(
        streamId: 'old',
        sequence: 5,
        startUtc: t1,
        endUtc: t1,
        rxBytes: 10,
        txBytes: 10,
      );
      expect(stale.accepted, isFalse);
      expect(stale.reason, 'stale_stream');
      final older = ledger.record(
        streamId: 's1',
        sequence: 2,
        startUtc: t1,
        endUtc: t1,
        rxBytes: 10,
        txBytes: 10,
      );
      expect(older.accepted, isFalse);
      expect(ledger.dayTotals(key).rxBytes, 1200);
    });

    test('跨日采样按本地午夜比例拆分，总量守恒', () {
      final ledger = _fixedLedger()..beginStream('s1');
      // 23:59:30 → 00:00:30 at UTC+8, exactly half on each local day.
      final start = DateTime.utc(2026, 12, 24, 15, 59, 30);
      final end = DateTime.utc(2026, 12, 24, 16, 0, 30);
      ledger.record(
        streamId: 's1',
        sequence: 1,
        startUtc: start,
        endUtc: end,
        rxBytes: 1000,
        txBytes: 400,
        appDeltas: const [
          AppTrafficDelta(app: 'chrome.exe', rxBytes: 301, txBytes: 100),
        ],
      );
      final day1 = ledger.dayTotals('2026-12-24');
      final day2 = ledger.dayTotals('2026-12-25');
      expect(day1.rxBytes, 500);
      expect(day1.txBytes, 200);
      expect(day2.rxBytes, 500);
      expect(day2.txBytes, 200);
      expect(day1.rxBytes + day2.rxBytes, 1000);
      final apps1 = ledger.appRanking(date: '2026-12-24');
      final apps2 = ledger.appRanking(date: '2026-12-25');
      expect(apps1.single.rxBytes + apps2.single.rxBytes, 301);
      expect(apps1.single.rxBytes, greaterThan(0));
      expect(apps2.single.rxBytes, greaterThan(0));
    });

    test('切换时区只影响后续采样，历史日期保持不变', () {
      var offset = const Duration(hours: 8);
      final ledger = UsageLedger(retentionDays: 30, offsetOf: (_) => offset)
        ..beginStream('s1');
      final firstStart = DateTime.utc(2026, 12, 24, 14, 59);
      final firstEnd = DateTime.utc(2026, 12, 24, 15, 0);
      ledger.record(
        streamId: 's1',
        sequence: 1,
        startUtc: firstStart,
        endUtc: firstEnd,
        rxBytes: 100,
        txBytes: 50,
      );
      expect(ledger.dayTotals('2026-12-24').rxBytes, 100);
      expect(ledger.dayTotals('2026-12-25').rxBytes, 0);

      // Move from UTC+8 to UTC+9 before the next sample. The next interval
      // lands on the local date computed with the new offset.
      offset = const Duration(hours: 9);
      ledger.record(
        streamId: 's1',
        sequence: 2,
        startUtc: firstEnd,
        endUtc: firstEnd.add(const Duration(minutes: 5)),
        rxBytes: 200,
        txBytes: 80,
      );
      expect(ledger.dayTotals('2026-12-24').rxBytes, 100);
      expect(ledger.dayTotals('2026-12-25').rxBytes, 200);
      expect(
        ledger.days.values.every((d) => d.rxBytes >= 0 && d.txBytes >= 0),
        isTrue,
      );
      expect(
        ledger.todayKey(firstEnd.add(const Duration(minutes: 5))),
        '2026-12-25',
      );
      final series = ledger.series(
        2,
        now: firstEnd.add(const Duration(minutes: 5)),
      );
      expect(series.map((d) => d.date).toList(), ['2026-12-24', '2026-12-25']);
      expect(series.last.rxBytes, 200);
    });

    test('跨午夜分别舍入时，每日应用总量仍受当日总量约束', () {
      final ledger = _fixedLedger()..beginStream('s1');
      ledger.record(
        streamId: 's1',
        sequence: 1,
        startUtc: DateTime.utc(2026, 12, 24, 15, 59, 59),
        endUtc: DateTime.utc(2026, 12, 24, 16, 0, 1),
        rxBytes: 3,
        txBytes: 0,
        appDeltas: [
          for (final app in ['a.exe', 'b.exe', 'c.exe'])
            AppTrafficDelta(app: app, rxBytes: 1, txBytes: 0),
        ],
      );
      for (final day in ledger.days.values) {
        expect(
          day.apps.values.fold(0, (sum, app) => sum + app.rxBytes),
          day.rxBytes,
        );
      }
      expect(ledger.appRanking().map((entry) => entry.rxBytes), [1, 1, 1]);
    });

    test('周/月汇总与零填充序列', () {
      final ledger = _fixedLedger();
      final now = DateTime.utc(2026, 12, 25, 4); // 12:00 UTC+8
      ledger.days['2026-12-25'] = UsageDay(
        date: '2026-12-25',
        rxBytes: 100,
        txBytes: 10,
      );
      ledger.days['2026-12-24'] = UsageDay(
        date: '2026-12-24',
        rxBytes: 200,
        txBytes: 20,
      );
      ledger.days['2026-12-01'] = UsageDay(
        date: '2026-12-01',
        rxBytes: 300,
        txBytes: 30,
      );
      ledger.days['2026-11-30'] = UsageDay(
        date: '2026-11-30',
        rxBytes: 400,
        txBytes: 40,
      );
      final week = ledger.weekTotals(now: now);
      expect(week.rxBytes, 100 + 200);
      final month = ledger.monthTotals(now: now);
      expect(month.rxBytes, 100 + 200 + 300);
      final series = ledger.series(7, now: now);
      expect(series, hasLength(7));
      expect(series.first.date, '2026-12-19');
      expect(series.last.date, '2026-12-25');
      expect(series.last.rxBytes, 100);
      expect(series[2].rxBytes, 0);
    });

    test('保留期 90/30/0、缩短前预览与清空', () {
      final ledger = _fixedLedger();
      final now = DateTime.utc(2026, 12, 25, 4);
      for (final date in [
        '2026-09-01',
        '2026-11-26',
        '2026-11-25',
        '2026-12-25',
      ]) {
        ledger.days[date] = UsageDay(date: date, rxBytes: 10, txBytes: 1);
      }
      expect(ledger.previewPurge(30, now: now), ['2026-09-01', '2026-11-25']);
      expect(ledger.previewPurge(90, now: now), ['2026-09-01']);
      expect(ledger.previewPurge(0, now: now), hasLength(4));
      expect(ledger.days, hasLength(4));

      ledger.setRetentionDays(30, now: now);
      expect(ledger.days.keys, unorderedEquals(['2026-11-26', '2026-12-25']));
      ledger.setRetentionDays(90, now: now);
      expect(ledger.days, hasLength(2));

      ledger.setRetentionDays(0, now: now);
      expect(ledger.days, isEmpty);
      // With "do not retain" samples are accepted but not stored.
      ledger.beginStream('s2');
      final accepted = ledger.record(
        streamId: 's2',
        sequence: 1,
        startUtc: now,
        endUtc: now.add(const Duration(seconds: 1)),
        rxBytes: 999,
        txBytes: 111,
      );
      expect(accepted.accepted, isTrue);
      expect(ledger.days, isEmpty);

      // Clear removes everything immediately.
      ledger.setRetentionDays(30, now: now);
      ledger.beginStream('s3');
      ledger.record(
        streamId: 's3',
        sequence: 1,
        startUtc: now,
        endUtc: now.add(const Duration(seconds: 1)),
        rxBytes: 5,
        txBytes: 5,
      );
      expect(ledger.days, isNotEmpty);
      ledger.clear();
      expect(ledger.days, isEmpty);
    });
  });

  group('T13 持久化、重启与控制器', () {
    test('清除等待已开始的写入并移除所有可恢复文件', () async {
      final dir = _tempDir('yunxian-usage-race-');
      final file = File('${dir.path}/usage.json');
      final store = _PausedUsageStore(file);
      final container = ProviderContainer(
        overrides: [usageStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      final notifier = container.read(usageProvider.notifier);
      await notifier.ready;
      notifier.beginStream('s1');
      final now = DateTime.now().toUtc();
      notifier.recordTraffic(
        _event(
          streamId: 's1',
          sequence: 1,
          start: now,
          end: now.add(const Duration(seconds: 1)),
          rxDelta: 20,
          txDelta: 4,
        ),
      );
      final write = notifier.flush();
      await store.started.future;
      final clear = notifier.clearHistory();
      expect(container.read(usageProvider).ledger.days, isEmpty);
      store.release.complete();
      await Future.wait([write, clear]);
      expect(dir.listSync(), isEmpty);
      expect((await store.load()).days, isEmpty);
    });

    test('到期数据从备份清除，启用不保留会在启动时清理旧文件', () async {
      final dir = _tempDir('yunxian-usage-privacy-');
      final file = File('${dir.path}/usage.json');
      final store = UsageStore(file);
      final ledger = UsageLedger(retentionDays: 90);
      final expired = ledger.todayKey(
        DateTime.now().subtract(const Duration(days: 45)),
      );
      final today = ledger.todayKey();
      ledger.days[today] = UsageDay(date: today, rxBytes: 1);
      ledger.days[expired] = UsageDay(date: expired, rxBytes: 9);
      await store.save(ledger);
      ledger.days.remove(expired);
      await store.save(ledger);
      expect(File('${file.path}.bak').existsSync(), isTrue);
      expect((await store.load()).days.keys, [today]);
      expect(File('${file.path}.bak').existsSync(), isFalse);
      expect((await store.load(retentionDays: 0)).days, isEmpty);
      expect(dir.listSync(), isEmpty);
    });
    test('存储保存/重启/备份恢复与清空后不可恢复', () async {
      final dir = _tempDir('yunxian-usage-');
      final file = File('${dir.path}/usage.json');
      final store = UsageStore(file);
      final t0 = DateTime.now().toUtc();
      final ledger = UsageLedger(
        retentionDays: 30,
        offsetOf: (_) => const Duration(hours: 8),
      )..beginStream('stream-a');
      final date = ledger.dateKeyFor(t0);
      ledger.record(
        streamId: 'stream-a',
        sequence: 7,
        startUtc: t0,
        endUtc: t0.add(const Duration(seconds: 1)),
        rxBytes: 4096,
        txBytes: 1024,
        appDeltas: const [
          AppTrafficDelta(app: 'chrome.exe', rxBytes: 4096, txBytes: 1024),
        ],
      );
      await store.save(ledger);
      expect(file.existsSync(), isTrue);
      expect(File('${file.path}.bak').existsSync(), isFalse);

      final reloaded = await store.load(
        retentionDays: 30,
        offsetOf: (_) => const Duration(hours: 8),
      );
      expect(reloaded.dayTotals(date).rxBytes, 4096);
      expect(reloaded.appRanking(date: date).single.app, 'chrome.exe');
      // Duplicate delivery of sequence 7 after restart is still rejected.
      final duplicate = reloaded.record(
        streamId: 'stream-a',
        sequence: 7,
        startUtc: t0,
        endUtc: t0.add(const Duration(seconds: 1)),
        rxBytes: 4096,
        txBytes: 1024,
      );
      expect(duplicate.accepted, isFalse);
      expect(reloaded.dayTotals(date).rxBytes, 4096);

      // A corrupt main file falls back to the backup copy.
      await store.save(reloaded);
      expect(File('${file.path}.bak').existsSync(), isTrue);
      await file.writeAsString('{broken');
      final recovered = await store.load(retentionDays: 30);
      expect(recovered.dayTotals(date).rxBytes, 4096);

      // Clearing history removes both live and backup copies.
      await store.clearAll();
      expect(await file.exists(), isFalse);
      expect(await File('${file.path}.bak').exists(), isFalse);
      final empty = await store.load(retentionDays: 30);
      expect(empty.days, isEmpty);
    });

    test('控制器实时记录、去重、连接列表、保留期与清空持久化', () async {
      final dir = _tempDir('yunxian-usage-ctrl-');
      final file = File('${dir.path}/usage.json');
      final store = UsageStore(file);
      final container = ProviderContainer(
        overrides: [
          usageStoreProvider.overrideWithValue(store),
          initialRetentionProvider.overrideWithValue(30),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(usageProvider.notifier);
      await notifier.ready;
      notifier.beginStream('stream-1');
      final t0 = DateTime.now().toUtc();
      const connection = ActiveConnection(
        id: 'c1',
        app: 'chrome.exe',
        host: 'video.example',
        destination: '203.0.113.10:443',
        network: 'tcp',
        rule: 'DomainSuffix',
        rulePayload: 'example.com',
        outbound: 'YUNXIAN-EXIT',
        uploadBytes: 10,
        downloadBytes: 20,
      );
      final event = _event(
        streamId: 'stream-1',
        sequence: 1,
        start: t0,
        end: t0.add(const Duration(seconds: 1)),
        rxDelta: 2048,
        txDelta: 512,
        apps: const [
          AppTrafficDelta(app: 'chrome.exe', rxBytes: 2048, txBytes: 512),
        ],
        connections: const [connection],
      );
      notifier.recordTraffic(event);
      expect(container.read(usageProvider).connections, hasLength(1));
      expect(
        container.read(usageProvider).connections.single.outbound,
        'YUNXIAN-EXIT',
      );
      final key = notifier.state.ledger.dateKeyFor(t0);
      expect(container.read(usageProvider).ledger.dayTotals(key).rxBytes, 2048);

      // Duplicate event is ignored, live connections still refresh.
      notifier.recordTraffic(event);
      expect(container.read(usageProvider).ledger.dayTotals(key).rxBytes, 2048);
      expect(container.read(usageProvider).connections, hasLength(1));
      await notifier.flush();

      // New controller with the same store recovers the history.
      final container2 = ProviderContainer(
        overrides: [
          usageStoreProvider.overrideWithValue(store),
          initialRetentionProvider.overrideWithValue(30),
        ],
      );
      addTearDown(container2.dispose);
      final notifier2 = container2.read(usageProvider.notifier);
      await notifier2.ready;
      expect(
        container2.read(usageProvider).ledger.dayTotals(key).rxBytes,
        2048,
      );

      // Clearing removes history from memory and disk; a restart stays empty.
      await notifier2.clearHistory();
      expect(container2.read(usageProvider).ledger.days, isEmpty);
      expect(await file.exists(), isFalse);
      final container3 = ProviderContainer(
        overrides: [
          usageStoreProvider.overrideWithValue(store),
          initialRetentionProvider.overrideWithValue(30),
        ],
      );
      addTearDown(container3.dispose);
      final notifier3 = container3.read(usageProvider.notifier);
      await notifier3.ready;
      expect(container3.read(usageProvider).ledger.days, isEmpty);

      // Retention 0 keeps live connections/real-time data available but does
      // not persist history.
      notifier3.beginStream('stream-2');
      await notifier3.setRetention(0);
      notifier3.recordTraffic(
        _event(
          streamId: 'stream-2',
          sequence: 1,
          start: t0,
          end: t0.add(const Duration(seconds: 1)),
          rxDelta: 1024,
          txDelta: 256,
          connections: const [connection],
        ),
      );
      expect(container3.read(usageProvider).retentionDays, 0);
      expect(container3.read(usageProvider).connections, hasLength(1));
      expect(container3.read(usageProvider).ledger.days, isEmpty);
      notifier3.clearConnections();
      expect(container3.read(usageProvider).connections, isEmpty);
    });

    test('缩短保留期前预览将被清除的日期', () async {
      final dir = _tempDir('yunxian-usage-preview-');
      final store = UsageStore(File('${dir.path}/usage.json'));
      final container = ProviderContainer(
        overrides: [
          usageStoreProvider.overrideWithValue(store),
          initialRetentionProvider.overrideWithValue(90),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(usageProvider.notifier);
      await notifier.ready;
      final ledger = notifier.state.ledger;
      final now = DateTime.now();
      final today = ledger.todayKey(now);
      ledger.days['2020-01-01'] = UsageDay(
        date: '2020-01-01',
        rxBytes: 1,
        txBytes: 1,
      );
      ledger.days[today] = UsageDay(
        date: today,
        rxBytes: 10,
        txBytes: 10,
        apps: {'chrome.exe': AppUsage(rxBytes: 10, txBytes: 10)},
      );
      expect(notifier.previewRetentionChange(30), contains('2020-01-01'));
      final allPreview = notifier.previewRetentionChange(0);
      expect(allPreview, containsAll(['2020-01-01', today]));
      expect(notifier.previewRetentionChange(30), isNot(contains(today)));
      await notifier.setRetention(30);
      expect(
        container.read(usageProvider).ledger.days.containsKey('2020-01-01'),
        isFalse,
      );
      expect(
        container.read(usageProvider).ledger.days.containsKey(today),
        isTrue,
      );
    });
  });
}
