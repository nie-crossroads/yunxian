// Run through the isolated Windows guest driver with the pinned Release core.
// Uses the production Windows engine, usage ledger and on-disk usage store.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/domain/usage.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/storage/usage_store.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'phase2_acceptance.dart' show MemRegistry;

const _initialZone = 'Dateline Standard Time';
const _changedZone = 'Line Islands Standard Time';
const _initialOffset = Duration(hours: -12);
const _changedOffset = Duration(hours: 14);

String _dateAt(DateTime utc, Duration offset) =>
    utc.toUtc().add(offset).toIso8601String().split('T').first;

Future<void> _until(bool Function() condition, String label) async {
  final timer = Stopwatch()..start();
  while (!condition()) {
    if (timer.elapsed > const Duration(seconds: 45)) {
      throw TimeoutException(label);
    }
    await Future<void>.delayed(const Duration(milliseconds: 120));
  }
}

Future<String> _zone(List<String> arguments) async {
  final command = await Process.run('tzutil.exe', arguments);
  if (command.exitCode != 0) {
    throw StateError('tzutil failed: ${command.stderr}');
  }
  return '${command.stdout}'.trim();
}

Map<String, Object?> _row(UsageDay row) =>
    jsonDecode(jsonEncode(row.toJson())) as Map<String, Object?>;

Future<void> main(List<String> args) async {
  if (!Platform.isWindows ||
      args.length != 3 ||
      Platform.environment['YUNXIAN_U43_HYPERV_GUEST'] != 'verified') {
    stderr.writeln('Use the Hyper-V U4-3 guest driver.');
    exitCode = 2;
    return;
  }
  final reportFile = File(args[2]);
  final paths = AppPaths(root: Directory(args[1]), coreDir: Directory(args[0]));
  final ledger = UsageLedger();
  final store = UsageStore(paths.usageFile);
  final checks = <Map<String, Object?>>[];
  final report = <String, Object?>{'id': 'U4-3', 'checks': checks};
  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: SystemProxyAdapter(MemRegistry()),
  );
  final samples = <EngineTrafficEvent>[];
  String? stream;
  final subscription = engine.events.listen((event) {
    if (event is EngineReadyEvent) {
      stream = event.streamId;
      ledger.beginStream(event.streamId);
    } else if (event is EngineTrafficEvent && event.streamId == stream) {
      final accepted = ledger.record(
        streamId: event.streamId,
        sequence: event.sequence,
        startUtc: event.startedAt!,
        endUtc: event.sampledAt!,
        rxBytes: event.rxDelta,
        txBytes: event.txDelta,
        appDeltas: event.appDeltas,
      );
      if (accepted.accepted) samples.add(event);
    }
  });

  void check(String id, bool passed, [Object? observed]) {
    checks.add({'id': id, 'passed': passed, 'observed': observed});
    stdout.writeln('${passed ? 'PASS' : 'FAIL'} $id $observed');
  }

  HttpServer? origin;
  Process? curl;
  Future<int>? curlBytes;
  Future<String>? curlErrors;
  var sending = true;
  var endTransfer = false;
  var served = 0;
  try {
    final started = DateTime.now().toUtc();
    final previousDate = _dateAt(started, _initialOffset);
    final previousDay = DateTime.parse('${previousDate}T00:00:00Z');
    final midnight = previousDay.add(const Duration(hours: 36));
    final midnightDate = _dateAt(midnight, _initialOffset);
    final newZoneDate = _dateAt(midnight, _changedOffset);
    final zone = await _zone(['/g']);
    check(
      'initial-guest-zone',
      zone == _initialZone && ledger.todayKey() == previousDate,
      {'zone': zone, 'utc': started.toIso8601String(), 'day': previousDate},
    );
    if (zone != _initialZone ||
        midnight.difference(started).inSeconds < 10 ||
        midnight.difference(started).inSeconds > 45) {
      throw StateError(
        'Expected the isolated guest to start shortly before midnight.',
      );
    }

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = server;
    final chunk = List<int>.filled(16 * 1024, 0x61);
    server.listen((request) async {
      if (request.method == 'POST') {
        await request.drain<void>();
        await request.response.close();
        return;
      }
      final response = request.response..bufferOutput = false;
      try {
        while (!endTransfer) {
          if (sending) {
            response.add(chunk);
            await response.flush();
            served += chunk.length;
          }
          await Future<void>.delayed(const Duration(milliseconds: 140));
        }
        await response.close();
      } on IOException {
        // The fixture may be cancelled during cleanup.
      }
    });

    await engine.activate(
      const SessionPlan(
        sessionId: 1,
        revision: 1,
        mode: RouteMode.direct,
        tun: false,
        proxy: true,
        lan: false,
      ),
    );
    final active = (await engine.journal.load())!;
    final corePid = active.core!.pid;
    final proxy = 'http://127.0.0.1:${active.mixedPort}';
    final url = 'http://127.0.0.1:${server.port}/u4-3';
    final curlArgs = [
      '--silent',
      '--show-error',
      '--fail',
      '--max-time',
      '100',
      '--proxy',
      proxy,
      '--noproxy',
      'unused.invalid',
    ];
    curl = await Process.start('curl.exe', [...curlArgs, '--no-buffer', url]);
    curlBytes = curl.stdout.fold(0, (sum, chunk) => sum + chunk.length);
    curlErrors = utf8.decoder.bind(curl.stderr).join();

    Future<void> sendUpload() async {
      final result = await Process.run('curl.exe', [
        ...curlArgs,
        '--data-binary',
        'x' * 2048,
        url,
      ]);
      if (result.exitCode != 0) {
        throw StateError('Fixture upload failed: ${result.stderr}');
      }
    }

    await sendUpload();
    await _until(
      () => ledger.dayTotals(previousDate).rxBytes > 0,
      'pre-midnight download',
    );
    await _until(
      () => ledger.dayTotals(midnightDate).rxBytes > 0,
      'post-midnight download',
    );
    await sendUpload();
    await _until(
      () =>
          ledger.dayTotals(midnightDate).txBytes > 0 &&
          (ledger.days[midnightDate]?.apps['curl.exe']?.rxBytes ?? 0) > 0,
      'post-midnight upload and application attribution',
    );

    sending = false;
    final pausedAt = samples.last.sequence;
    await _until(
      () =>
          samples.last.sequence >= pausedAt + 2 &&
          samples.last.rxDelta == 0 &&
          samples.last.txDelta == 0,
      'quiet sample before changing zone',
    );
    await store.save(ledger);
    final before = {
      for (final day in ledger.days.entries) day.key: _row(day.value),
    };
    final crossing = samples
        .where(
          (event) =>
              event.startedAt!.isBefore(midnight) &&
              event.sampledAt!.isAfter(midnight) &&
              event.rxDelta > 0,
        )
        .toList();
    check('cross-midnight-positive-sample', crossing.isNotEmpty, [
      for (final event in crossing)
        {
          'startUtc': event.startedAt!.toIso8601String(),
          'endUtc': event.sampledAt!.toIso8601String(),
          'rx': event.rxDelta,
          'tx': event.txDelta,
        },
    ]);
    check(
      'two-calendar-days',
      before.length == 2 &&
          before.containsKey(previousDate) &&
          before.containsKey(midnightDate) &&
          ledger.dayTotals(previousDate).txBytes > 0 &&
          ledger.dayTotals(midnightDate).txBytes > 0,
      before,
    );

    final beforeSwitch = DateTime.now().toUtc();
    await _zone(['/s', _changedZone]);
    final afterSwitch = DateTime.now().toUtc();
    final installedZone = await _zone(['/g']);
    check(
      'os-zone-changed-without-utc-jump',
      installedZone == _changedZone &&
          afterSwitch.difference(beforeSwitch).abs() <
              const Duration(seconds: 5),
      {
        'zone': installedZone,
        'beforeUtc': beforeSwitch.toIso8601String(),
        'afterUtc': afterSwitch.toIso8601String(),
      },
    );
    check('same-process-observes-new-date', ledger.todayKey() == newZoneDate, {
      'actual': ledger.todayKey(),
      'expected': newZoneDate,
      'dartOffsetMinutes': DateTime.now().timeZoneOffset.inMinutes,
    });

    final switchedAt = samples.last.sequence;
    await _until(
      () => samples.last.sequence >= switchedAt + 2,
      'sample after changing zone',
    );
    sending = true;
    await sendUpload();
    // Continue sampling even if the implementation misattributes this stage.
    final afterResume = samples.last.sequence;
    await _until(
      () => samples.last.sequence >= afterResume + 3,
      'collect post-change data',
    );
    endTransfer = true;
    final curlExit = await curl.exitCode.timeout(const Duration(seconds: 10));
    final body = await curlBytes;
    check('controlled-response', curlExit == 0 && body == served && body > 0, {
      'exit': curlExit,
      'receivedPayload': body,
      'servedPayload': served,
      'stderr': await curlErrors,
    });
    final remained = (await engine.journal.load())?.core?.pid;
    check(
      'same-live-kernel',
      remained == corePid &&
          stream?.isNotEmpty == true &&
          samples.every((event) => event.streamId == stream),
      {'kernelPid': remained, 'sampleCount': samples.length},
    );
    final stopped = await engine.stop(1);
    check(
      'engine-cleanup',
      stopped?.hasPending == false && !await paths.journalFile.exists(),
    );
    await store.save(ledger);

    final after = {
      for (final day in ledger.days.entries) day.key: _row(day.value),
    };
    check(
      'old-rows-unchanged',
      before.entries.every(
        (entry) => jsonEncode(entry.value) == jsonEncode(after[entry.key]),
      ),
      {'historical': before, 'final': after},
    );
    check(
      'new-data-on-new-local-day',
      after.length == 3 &&
          ledger.dayTotals(newZoneDate).rxBytes > 0 &&
          ledger.dayTotals(newZoneDate).txBytes > 0,
      newZoneDate,
    );

    final sampleRx = samples.fold<int>(
      0,
      (sum, sample) => sum + sample.rxDelta,
    );
    final sampleTx = samples.fold<int>(
      0,
      (sum, sample) => sum + sample.txDelta,
    );
    final finals = samples.last.traffic;
    final recorded = ledger.totalsForDates(ledger.days.keys);
    check(
      'daily-totals-conserve-kernel-counters',
      recorded.rxBytes == sampleRx &&
          recorded.txBytes == sampleTx &&
          sampleRx == finals.rxTotal &&
          sampleTx == finals.txTotal,
      {
        'dailySumRx': recorded.rxBytes,
        'dailySumTx': recorded.txBytes,
        'sampleRx': sampleRx,
        'sampleTx': sampleTx,
        'kernelRx': finals.rxTotal,
        'kernelTx': finals.txTotal,
      },
    );
    final expectedCurl = samples.fold<int>(
      0,
      (sum, sample) =>
          sum +
          math.min(
            sample.rxDelta,
            sample.appDeltas
                .where((item) => item.app == 'curl.exe')
                .fold<int>(0, (bytes, app) => bytes + app.rxBytes),
          ),
    );
    final attributed = ledger.days.values.fold<int>(
      0,
      (sum, day) => sum + (day.apps['curl.exe']?.rxBytes ?? 0),
    );
    check(
      'app-attribution-conserved',
      attributed == expectedCurl &&
          ledger.days.values.every(
            (day) =>
                (day.apps['curl.exe']?.rxBytes ?? 0) > 0 &&
                day.apps.values.fold<int>(0, (sum, app) => sum + app.rxBytes) <=
                    day.rxBytes &&
                day.apps.values.fold<int>(0, (sum, app) => sum + app.txBytes) <=
                    day.txBytes,
          ),
      {'curlRx': attributed, 'expectedCurlRx': expectedCurl},
    );
    final reloaded = await store.load();
    check(
      'persisted-rows-and-sequence',
      jsonEncode(reloaded.toJson()) == jsonEncode(ledger.toJson()) &&
          reloaded.lastSequence(stream!) == samples.last.sequence,
      {'days': after.keys.toList(), 'lastSequence': samples.last.sequence},
    );
  } catch (error, stack) {
    check('harness', false, '$error');
    stderr.writeln(stack);
  } finally {
    endTransfer = true;
    curl?.kill();
    await origin?.close(force: true);
    await engine.stop(1);
    await subscription.cancel();
    final passed =
        checks.isNotEmpty && checks.every((check) => check['passed'] == true);
    report['passed'] = passed;
    await reportFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(report),
      flush: true,
    );
    exitCode = passed ? 0 : 1;
  }
}
