// Phase-3 AWS cold-connect and cancel acceptance for the real Release core.
//
// Run from client/ with the ordinary (or an isolated) app data directory:
//
//   dart run tool/phase3_cold_connect.dart --server-id=aws-sydney \
//     --server-ip=3.107.49.112 --rounds=3 \
//     --report=../.cache/phase3-deepseek/cold-connect.json
//
// Each round makes a single activation attempt without retry so that the
// first-try success rate and failure code are recorded honestly. System proxy
// values are restored by the real engine and checked after every round.
// Cancel trials call stop() while activation is in flight, then wait past the
// old 3 second probe deadline to check for late ready events, kernel processes
// or a recovery journal. No private key, controller secret or proxy value is
// written to the report.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/control_client.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

String? arg(List<String> args, String name) {
  for (final a in args) {
    if (a.startsWith('--$name=')) return a.substring(name.length + 3);
  }
  return null;
}

Future<int> mihomoCount() async {
  final r = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    "@(Get-Process mihomo -ErrorAction SilentlyContinue).Count",
  ]);
  return int.tryParse('${r.stdout}'.trim()) ?? -1;
}

Future<void> main(List<String> args) async {
  final serverId = arg(args, 'server-id') ?? 'aws-sydney';
  final serverIp = arg(args, 'server-ip');
  final reportPath =
      arg(args, 'report') ?? '../.cache/phase3-deepseek/cold-connect.json';
  final rounds = int.tryParse(arg(args, 'rounds') ?? '') ?? 3;
  if (serverIp == null || serverIp.isEmpty) {
    stderr.writeln('--server-ip is required');
    exitCode = 2;
    return;
  }
  final modes = (arg(args, 'modes') ?? 'rule,global')
      .split(',')
      .where((m) => m.isNotEmpty)
      .toList();
  final delayList = (arg(args, 'cancel-delays') ?? '250,1200,2500')
      .split(',')
      .map((value) => int.tryParse(value))
      .whereType<int>()
      .toList();

  final paths = AppPaths.resolve();
  stdout.writeln('appData=${paths.root.path}');
  final profileForLog = await JsonServerRepository(paths.serversFile).list();
  String? healthCheckForLog;
  for (final profile in profileForLog) {
    if (profile.id == serverId) healthCheckForLog = profile.healthCheckUrl;
  }
  stdout.writeln('healthCheckUrl=${healthCheckForLog ?? '(engine default)'}');
  final registry = WindowsRegistryStore();
  final proxy = SystemProxyAdapter(registry);
  final probe = proxy.observe();
  final before = {
    'ProxyEnable': probe.enable?.value,
    'ProxyServer': probe.server?.value,
    'ProxyOverride': probe.override?.value,
  };
  if (probe.hasEnabledProxy || probe.hasAutoConfig) {
    stderr.writeln('A system proxy is already active; disable it first.');
    exitCode = 3;
    return;
  }

  bool restored() {
    final o = proxy.observe();
    return o.enable?.value == before['ProxyEnable'] &&
        o.server?.value == before['ProxyServer'] &&
        o.override?.value == before['ProxyOverride'];
  }

  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: proxy,
    journal: RecoveryJournal(paths.journalFile),
    keyStore: FileDeviceKeyStore(directory: paths.keysDir),
    servers: JsonServerRepository(paths.serversFile),
    exitProbeTimeout: const Duration(seconds: 15),
  );
  final events = <Map<String, Object?>>[];
  var cancelIssued = false;
  final subscription = engine.events.listen((event) {
    events.add({
      'type': event.runtimeType.toString(),
      'afterCancel': cancelIssued,
      if (event is EngineReadyEvent) 'sessionId': event.sessionId,
      if (event is EngineLostEvent) 'code': event.failure.code.name,
    });
  });
  final baselineMihomo = await mihomoCount();
  var session = 900;
  final coldRounds = <Map<String, Object?>>[];
  final cancelTrials = <Map<String, Object?>>[];
  var passed = 0;
  var failed = 0;

  void check(String id, bool ok, String detail) {
    if (ok) {
      passed++;
    } else {
      failed++;
    }
    stdout.writeln('${ok ? '[PASS]' : '[FAIL]'} $id: $detail');
  }

  try {
    for (final mode in modes) {
      for (var round = 1; round <= rounds; round++) {
        stdout.writeln('\n=== cold mode=$mode round=$round ===');
        final plan = SessionPlan(
          sessionId: ++session,
          revision: 1,
          mode: switch (mode) {
            'global' => RouteMode.global,
            'direct' => RouteMode.direct,
            _ => RouteMode.rule,
          },
          tun: false,
          proxy: true,
          lan: true,
          serverId: serverId,
        );
        final startedAt = DateTime.now().toUtc().toIso8601String();
        final sw = Stopwatch()..start();
        EngineFailure? failure;
        var connected = false;
        try {
          await engine.activate(plan);
          connected = true;
        } on EngineFailure catch (error) {
          failure = error;
        }
        final activationMs = sw.elapsedMilliseconds;
        final failureCause = failure?.cause;
        final lastDiagnostics = failure == null
            ? const <String>[]
            : engine.diagnosticsLog.reversed
                  .take(12)
                  .toList()
                  .reversed
                  .toList();
        var exitMatches = false;
        var exitHttp = 0;
        String? portText;
        if (connected) {
          final port = (await engine.journal.load())?.mixedPort;
          portText = port == null ? null : 'assigned';
          if (port != null) {
            final r = await Process.run(
              'curl.exe',
              [
                '-sS',
                '--max-time',
                '20',
                '-x',
                'http://127.0.0.1:$port',
                'https://checkip.amazonaws.com',
                '-w',
                '\n__HTTP__%{http_code}',
              ],
              stdoutEncoding: null,
              stderrEncoding: null,
            );
            final out = utf8.decode(
              r.stdout as List<int>,
              allowMalformed: true,
            );
            final marker = RegExp(r'__HTTP__(\d+)').firstMatch(out);
            exitHttp = int.tryParse(marker?.group(1) ?? '') ?? 0;
            final body = marker == null ? out : out.substring(0, marker.start);
            exitMatches = exitHttp == 200 && body.trim() == serverIp;
          }
        }
        final stopSw = Stopwatch()..start();
        final report = await engine.stop(plan.sessionId);
        final stopMs = stopSw.elapsedMilliseconds;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final mihomoAfterStop = await mihomoCount();
        final roundResult = <String, Object?>{
          'mode': mode,
          'round': round,
          'startedAt': startedAt,
          'singleAttempt': true,
          'connected': connected,
          'activationMs': activationMs,
          if (failure != null) 'failureCode': failure.code.name,
          if (failure != null) 'failureStep': failure.step.name,
          if (failure != null) 'retryable': failure.retryable,
          if (failure != null) 'message': failure.message,
          if (failureCause != null)
            'causeType': failureCause.runtimeType.toString(),
          if (failureCause is ControlApiException)
            'controlStatus': failureCause.statusCode,
          if (failureCause is ControlApiException)
            'controlMessage': failureCause.message,
          if (lastDiagnostics.isNotEmpty) 'diagnosticsTail': lastDiagnostics,
          'exitCheckPassed': exitMatches,
          'exitHttp': exitHttp,
          'mixedPortAssigned': portText != null,
          'stopMs': stopMs,
          'pending': report?.hasPending,
          'coreStopped': report?.coreStopped,
          'journalExists': paths.journalFile.existsSync(),
          'proxyRestored': restored(),
          'mihomoProcessesAfterStop': mihomoAfterStop,
        };
        coldRounds.add(roundResult);
        check(
          'cold.$mode.$round',
          connected &&
              exitMatches &&
              report?.hasPending == false &&
              !paths.journalFile.existsSync() &&
              restored() &&
              mihomoAfterStop == baselineMihomo,
          'connected=$connected activationMs=$activationMs '
              'failure=${failure?.code.name} exitMatches=$exitMatches '
              'stopMs=$stopMs restored=${restored()} '
              'journal=${paths.journalFile.existsSync()} '
              'mihomo=$mihomoAfterStop baseline=$baselineMihomo',
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }

    for (final mode in modes) {
      for (final delayMs in delayList) {
        stdout.writeln('\n=== cancel mode=$mode delayMs=$delayMs ===');
        final plan = SessionPlan(
          sessionId: ++session,
          revision: 1,
          mode: switch (mode) {
            'global' => RouteMode.global,
            'direct' => RouteMode.direct,
            _ => RouteMode.rule,
          },
          tun: false,
          proxy: true,
          lan: true,
          serverId: serverId,
        );
        final startedAt = DateTime.now().toUtc().toIso8601String();
        final sw = Stopwatch()..start();
        EngineFailure? failure;
        Object? unexpectedError;
        var connected = false;
        cancelIssued = false;
        final pending = engine
            .activate(plan)
            .then<void>(
              (_) {
                connected = true;
              },
              onError: (Object error) {
                if (error is EngineFailure) {
                  failure = error;
                } else {
                  unexpectedError = error;
                }
              },
            );
        await Future<void>.delayed(Duration(milliseconds: delayMs));
        final completedBeforeCancel = connected || failure != null;
        cancelIssued = true;
        final cancelIssuedAt = DateTime.now().toUtc().toIso8601String();
        final stopSw = Stopwatch()..start();
        final report = await engine.stop(plan.sessionId);
        await pending;
        final stopWaitMs = stopSw.elapsedMilliseconds;
        final activationMs = sw.elapsedMilliseconds;
        await Future<void>.delayed(const Duration(seconds: 6));
        final lateReady = events
            .where(
              (e) =>
                  e['afterCancel'] == true && e['type'] == 'EngineReadyEvent',
            )
            .length;
        final mihomoAfter = await mihomoCount();
        final runtimeYaml = paths.runtimeDir.existsSync()
            ? paths.runtimeDir
                  .listSync()
                  .where((e) => e is File && e.path.endsWith('.yaml'))
                  .length
            : 0;
        final cancelled =
            failure != null && failure!.code == FailureCode.cancelled;
        final result = <String, Object?>{
          'mode': mode,
          'cancelDelayMs': delayMs,
          'startedAt': startedAt,
          'cancelIssuedAt': cancelIssuedAt,
          'completedBeforeCancel': completedBeforeCancel,
          'connectedBeforeCancel': connected,
          'cancelled': cancelled,
          if (failure != null) 'failureCode': failure?.code.name,
          if (failure != null) 'failureStep': failure?.step.name,
          if (unexpectedError != null)
            'unexpectedError': unexpectedError.runtimeType.toString(),
          'activationMs': activationMs,
          'stopWaitMs': stopWaitMs,
          'pending': report?.hasPending,
          'journalExists': paths.journalFile.existsSync(),
          'proxyRestored': restored(),
          'mihomoProcessesAfterSettle': mihomoAfter,
          'lateReadyEvents': lateReady,
          'runtimeYamlFiles': runtimeYaml,
        };
        cancelTrials.add(result);
        check(
          'cancel.$mode.$delayMs',
          !completedBeforeCancel &&
              cancelled &&
              (report == null || !report.hasPending) &&
              !paths.journalFile.existsSync() &&
              restored() &&
              mihomoAfter == baselineMihomo &&
              lateReady == 0 &&
              runtimeYaml == 0,
          'completedBeforeCancel=$completedBeforeCancel '
              'failure=${failure?.code.name} activationMs=$activationMs '
              'stopWaitMs=$stopWaitMs restored=${restored()} '
              'journal=${paths.journalFile.existsSync()} '
              'mihomo=$mihomoAfter lateReady=$lateReady runtimeYaml=$runtimeYaml',
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
  } finally {
    try {
      await engine.stop(session);
    } finally {
      await subscription.cancel();
    }
  }

  final report = <String, Object?>{
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'platform': Platform.operatingSystem,
    'osVersionAscii': Platform.operatingSystemVersion
        .replaceAll(RegExp(r'[^\x20-\x7E]'), '')
        .replaceAll('"', '')
        .trim(),
    'serverId': serverId,
    'serverExitIp': serverIp,
    'proxyBefore': {
      'enabled': probe.hasEnabledProxy,
      'hadAutoConfig': probe.hasAutoConfig,
      'overridePresent': probe.override != null,
    },
    'baselineMihomoProcesses': baselineMihomo,
    'coldRounds': coldRounds,
    'cancelTrials': cancelTrials,
    'events': events,
    'summary': {'passed': passed, 'failed': failed},
  };
  final file = File(reportPath);
  await file.parent.create(recursive: true);
  await file.writeAsString(const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln(
    '\nRESULT passed=$passed failed=$failed report=${file.absolute.path}',
  );
  exitCode = failed == 0 ? 0 : 1;
}
