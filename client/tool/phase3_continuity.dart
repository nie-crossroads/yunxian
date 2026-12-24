// Dual-intake continuity check for the live AWS peer. Runs elevated because
// the TUN intake requires administrator rights.
//
//   dart run tool/phase3_continuity.dart --server-ip=3.107.49.112 \
//     --report=../tool/phase3_continuity_report.json
//
// For each direction of closing one entry, a rate-limited 2 MiB download is
// already flowing when the other entry is removed. The download must finish,
// the mihomo PID must stay the same, the traffic counters must not reset, and
// a new request must succeed through the remaining entry.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

class Rec {
  final entries = <Map<String, Object?>>[];
  int passed = 0;
  int failed = 0;
  void check(String id, bool ok, String detail) {
    entries.add({'id': id, 'passed': ok, 'detail': detail});
    if (ok) {
      passed++;
    } else {
      failed++;
    }
    stdout.writeln('${ok ? '[PASS]' : '[FAIL]'} $id: $detail');
  }
}

String? arg(List<String> args, String name) {
  for (final a in args) {
    if (a.startsWith('--$name=')) return a.substring(name.length + 3);
  }
  return null;
}

Future<String> runPowerShell(String command) async {
  final r = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    command,
  ]);
  return '${r.stdout}'.trim();
}

Future<bool> yunxianUp() async => (await runPowerShell(
  "try { if ((Get-NetAdapter -Name Yunxian -ErrorAction Stop).Status -eq 'Up') { 'yes' } else { 'no' } } catch { 'no' }",
)).toLowerCase().endsWith('yes');

Future<bool> yunxianDefaultRoute() async => (await runPowerShell(
  "\$r = @(Get-NetRoute -ErrorAction SilentlyContinue -DestinationPrefix '0.0.0.0/0' | Where-Object { \$_.InterfaceAlias -eq 'Yunxian' }); if (\$r.Count -gt 0) { 'yes' } else { 'no' }",
)).toLowerCase().endsWith('yes');

Future<bool> waitTunGone() async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < const Duration(seconds: 3)) {
    if (!await yunxianUp() && !await yunxianDefaultRoute()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  return false;
}

Future<void> main(List<String> args) async {
  final reportPath =
      arg(args, 'report') ?? '../tool/phase3_continuity_report.json';
  final serverIp = arg(args, 'server-ip');
  if (serverIp == null) {
    stderr.writeln('--server-ip is required');
    exitCode = 2;
    return;
  }
  final rec = Rec();
  final paths = AppPaths.resolve();
  final registry = WindowsRegistryStore();
  final proxy = SystemProxyAdapter(registry);
  final before = proxy.observe();
  if (before.hasEnabledProxy || before.hasAutoConfig) {
    stderr.writeln('A system proxy is already active; disable it first.');
    exitCode = 3;
    return;
  }
  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: proxy,
    journal: RecoveryJournal(paths.journalFile),
    keyStore: FileDeviceKeyStore(directory: paths.keysDir),
    servers: JsonServerRepository(paths.serversFile),
    exitProbeTimeout: const Duration(seconds: 15),
  );
  TrafficSnapshot? traffic;
  final events = engine.events.listen((event) {
    if (event is EngineTrafficEvent) traffic = event.traffic;
  });

  Future<void> activate(
    int sessionId, {
    required bool tun,
    required bool proxyOn,
  }) => engine.activate(
    SessionPlan(
      sessionId: sessionId,
      revision: 1,
      mode: RouteMode.global,
      tun: tun,
      proxy: proxyOn,
      lan: true,
      serverId: 'aws-sydney',
    ),
  );

  bool proxyRestored() {
    final o = proxy.observe();
    return o.enable?.value == before.enable?.value &&
        o.server?.value == before.server?.value &&
        o.override?.value == before.override?.value;
  }

  final downloadDir = Directory.systemTemp.createTempSync('yunxian-cont-');
  Process? activeDownload;
  Future<(Process, File)> startDownload(
    String name,
    List<String> proxyArgs,
  ) async {
    final file = File('${downloadDir.path}${Platform.pathSeparator}$name.bin');
    final process = await Process.start('curl.exe', [
      '-sS',
      '--max-time',
      '60',
      '--limit-rate',
      '250k',
      ...proxyArgs,
      '-o',
      file.path,
      'https://speed.cloudflare.com/__down?bytes=2097152',
    ]);
    activeDownload = process;
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final deadline = Stopwatch()..start();
    while (deadline.elapsed < const Duration(seconds: 15)) {
      if (file.existsSync() && file.lengthSync() > 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return (process, file);
  }

  Future<bool> finishDownload(Process p, File file) async {
    final code = await p.exitCode;
    activeDownload = null;
    stdout.writeln(
      'download ${file.uri.pathSegments.last} exit=$code size=${file.existsSync() ? file.lengthSync() : -1}',
    );
    return code == 0 && file.existsSync() && file.lengthSync() == 2097152;
  }

  var sessionId = 93001;
  try {
    // -----------------------------------------------------------------------
    // close proxy, keep TUN; the in-flight download through the retained TUN
    // intake must continue
    // -----------------------------------------------------------------------
    final s1 = sessionId;
    await activate(s1, tun: true, proxyOn: true);
    var port = (await engine.journal.load())?.mixedPort;
    final pid0 = (await engine.journal.load())?.core?.pid;
    final first = await startDownload('tun-inbound', ['--noproxy', '*']);
    final firstBytes = first.$2.existsSync() ? first.$2.lengthSync() : 0;
    final trafficBefore1 = traffic;
    final sw1 = Stopwatch()..start();
    await activate(s1, tun: true, proxyOn: false);
    final proxyOffMs = sw1.elapsedMilliseconds;
    final pid1 = (await engine.journal.load())?.core?.pid;
    final firstComplete = await finishDownload(first.$1, first.$2);
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    final trafficAfter1 = traffic;
    final afterProxyRestore = proxy.observe();
    final newRule = await Process.run('curl.exe', [
      '-sS',
      '--max-time',
      '20',
      '--noproxy',
      '*',
      'https://checkip.amazonaws.com',
    ]);
    rec.check(
      'T07.continuity.closeProxy.keepTun.downloadCompletes',
      firstBytes > 0 && firstBytes < 2097152 && firstComplete,
      'beforeBytes=$firstBytes complete=$firstComplete toggleMs=$proxyOffMs',
    );
    rec.check(
      'T07.continuity.closeProxy.sameKernelPid',
      pid0 != null && pid1 == pid0,
      'pidBefore=$pid0 pidAfter=$pid1',
    );
    rec.check(
      'T07.continuity.closeProxy.trafficAndProxyState',
      trafficAfter1 != null &&
          trafficBefore1 != null &&
          trafficAfter1.rxTotal >= trafficBefore1.rxTotal &&
          trafficAfter1.rxTotal > 0 &&
          proxyRestored() &&
          await yunxianUp() &&
          await yunxianDefaultRoute(),
      'beforeRx=${trafficBefore1?.rxTotal} afterRx=${trafficAfter1?.rxTotal} '
          'proxyEnable=${afterProxyRestore.enable?.value} tunUp=${await yunxianUp()}',
    );
    rec.check(
      'T07.continuity.closeProxy.remainingTunWorks',
      newRule.exitCode == 0 && '${newRule.stdout}'.trim() == serverIp,
      'exit=${'${newRule.stdout}'.trim() == serverIp} code=${newRule.exitCode}',
    );
    final stop1 = await engine.stop(s1);
    final tunnelGone1 = await waitTunGone();
    rec.check(
      'T11.recovery.continuity.closeProxy.restore',
      proxyRestored() &&
          stop1?.hasPending == false &&
          !paths.journalFile.existsSync() &&
          stop1?.coreStopped == true &&
          tunnelGone1,
      'proxyRestored=${proxyRestored()} pending=${stop1?.hasPending} '
          'coreStopped=${stop1?.coreStopped} journal=${paths.journalFile.existsSync()} tunGone=$tunnelGone1',
    );

    // -----------------------------------------------------------------------
    // close TUN, keep proxy; the in-flight download through the retained HTTP
    // inbound must continue
    // -----------------------------------------------------------------------
    final s2 = ++sessionId;
    await activate(s2, tun: true, proxyOn: true);
    port = (await engine.journal.load())?.mixedPort;
    final pidB0 = (await engine.journal.load())?.core?.pid;
    final second = await startDownload('http-inbound', [
      '-x',
      'http://127.0.0.1:$port',
    ]);
    final secondBytes = second.$2.existsSync() ? second.$2.lengthSync() : 0;
    final trafficBefore2 = traffic;
    final sw2 = Stopwatch()..start();
    await activate(s2, tun: false, proxyOn: true);
    final tunOffMs = sw2.elapsedMilliseconds;
    final pidB1 = (await engine.journal.load())?.core?.pid;
    final secondComplete = await finishDownload(second.$1, second.$2);
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    final trafficAfter2 = traffic;
    final activeProxy = proxy.observe();
    final remaining = await Process.run('curl.exe', [
      '-sS',
      '--max-time',
      '20',
      '-x',
      'http://127.0.0.1:$port',
      'https://checkip.amazonaws.com',
    ]);
    rec.check(
      'T07.continuity.closeTun.keepProxy.downloadCompletes',
      secondBytes > 0 && secondBytes < 2097152 && secondComplete,
      'beforeBytes=$secondBytes complete=$secondComplete toggleMs=$tunOffMs',
    );
    rec.check(
      'T07.continuity.closeTun.sameKernelPid',
      pidB0 != null && pidB1 == pidB0,
      'pidBefore=$pidB0 pidAfter=$pidB1',
    );
    rec.check(
      'T07.continuity.closeTun.trafficAndProxyState',
      trafficAfter2 != null &&
          trafficBefore2 != null &&
          trafficAfter2.rxTotal >= trafficBefore2.rxTotal &&
          activeProxy.enable?.value == 1 &&
          activeProxy.server?.value == '127.0.0.1:$port' &&
          !await yunxianUp() &&
          !await yunxianDefaultRoute(),
      'beforeRx=${trafficBefore2?.rxTotal} afterRx=${trafficAfter2?.rxTotal} '
          'proxyEnable=${activeProxy.enable?.value} tunUp=${await yunxianUp()}',
    );
    rec.check(
      'T07.continuity.closeTun.remainingProxyWorks',
      remaining.exitCode == 0 && '${remaining.stdout}'.trim() == serverIp,
      'exit=${'${remaining.stdout}'.trim() == serverIp} code=${remaining.exitCode}',
    );
    final stop2 = await engine.stop(s2);
    rec.check(
      'T11.recovery.continuity.closeTun.restore',
      proxyRestored() &&
          stop2?.hasPending == false &&
          !paths.journalFile.existsSync() &&
          stop2?.coreStopped == true &&
          await waitTunGone(),
      'proxyRestored=${proxyRestored()} pending=${stop2?.hasPending} '
          'coreStopped=${stop2?.coreStopped} journal=${paths.journalFile.existsSync()}',
    );
  } finally {
    try {
      activeDownload?.kill();
      await activeDownload?.exitCode;
      await engine.stop(sessionId);
    } finally {
      await events.cancel();
      downloadDir.deleteSync(recursive: true);
    }
  }
  final report = {
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'intake': 'both',
    'mode': 'global',
    'serverExitIp': serverIp,
    'checks': rec.entries,
    'summary': {'passed': rec.passed, 'failed': rec.failed},
  };
  final file = File(reportPath);
  await file.parent.create(recursive: true);
  await file.writeAsString(const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln(
    '\nRESULT passed=${rec.passed} failed=${rec.failed} report=${file.absolute.path}',
  );
  exitCode = rec.failed == 0 ? 0 : 1;
}
