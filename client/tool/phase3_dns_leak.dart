// Controlled client-side DNS leak observation for the real TUN intake.
// Runs elevated: TUN and pktmon both require administrator rights.
//
//   dart run tool/phase3_dns_leak.dart \
//     --report=../tool/phase3_dns_leak_report.json
//
// Capture scope is the physical Intel NIC only and UDP/TCP port 53. With TUN
// active, unique DNS names resolved through the Windows resolver and explicit
// UDP/TCP 53 must not appear on the physical NIC. A positive control with TUN
// disabled must show the same kind of query on the physical NIC.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

String tag() => DateTime.now().microsecondsSinceEpoch.toRadixString(16);

Future<ProcessResult> ps(String command) =>
    Process.run('powershell.exe', ['-NoProfile', '-Command', command]);

Future<ProcessResult> pktmon(List<String> arguments) =>
    Process.run('pktmon.exe', arguments);

Future<void> pktmonStopQuiet() async {
  try {
    await pktmon(['stop']);
  } catch (_) {}
}

Future<String> resolve(String arguments) async {
  final r = await ps(
    "\$ErrorActionPreference='SilentlyContinue'; Resolve-DnsName $arguments -ErrorAction SilentlyContinue | Out-String",
  );
  return '${r.stdout}';
}

bool hasFakeIp(String text) =>
    RegExp(r'\b198\.18\.\d{1,3}\.\d{1,3}\b').hasMatch(text);

Future<void> clearDnsCache() async {
  await ps('Clear-DnsClientCache');
}

bool containsToken(File pcap, String token) {
  if (!pcap.existsSync()) return false;
  final bytes = pcap.readAsBytesSync();
  final text = latin1.decode(bytes, allowInvalid: true);
  // DNS names are wire-encoded as length-prefixed labels without dots; the
  // unique first label is the part that survives that encoding verbatim.
  return text.contains(token.split('.').first);
}

Future<void> main(List<String> args) async {
  String? arg(String name) {
    for (final a in args) {
      if (a.startsWith('--$name=')) return a.substring(name.length + 3);
    }
    return null;
  }

  final reportPath = arg('report') ?? '../tool/phase3_dns_leak_report.json';
  final paths = AppPaths.resolve();
  final registry = WindowsRegistryStore();
  final proxy = SystemProxyAdapter(registry);
  final before = proxy.observe();
  if (before.hasEnabledProxy || before.hasAutoConfig) {
    stderr.writeln('A system proxy is already active; disable it first.');
    exitCode = 3;
    return;
  }
  final rec = Rec();
  final work = Directory.systemTemp.createTempSync('yunxian-dnsleak-');
  final etl = File('${work.path}${Platform.pathSeparator}leak.etl');
  final pcap = File('${work.path}${Platform.pathSeparator}leak.pcapng');
  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: proxy,
    journal: RecoveryJournal(paths.journalFile),
    keyStore: FileDeviceKeyStore(directory: paths.keysDir),
    servers: JsonServerRepository(paths.serversFile),
    exitProbeTimeout: const Duration(seconds: 15),
  );
  const sessionId = 95001;

  // Positive-control tokens use a separate name because the Windows resolver
  // may cache answers across the capture boundary.
  final t1 = 'p3-${tag()}-a.example.com';
  final t2 = 'p3-${tag()}-b.example.com';
  final t3 = 'p3-${tag()}-c.example.com';
  final p1 = 'p3-${tag()}-1.example.com';
  final p2 = 'p3-${tag()}-2.example.com';
  final p3 = 'p3-${tag()}-3.example.com';

  try {
    await pktmonStopQuiet();
    await pktmon(['filter', 'remove']);
    final add = await pktmon(['filter', 'add', 'phase3dns', '-p', '53']);
    final start = await pktmon([
      'start',
      '--capture',
      '--comp',
      '12',
      '--pkt-size',
      '256',
      '--file-name',
      etl.path,
      '--file-size',
      '32',
    ]);
    rec.check(
      'T11.dns.leak.captureStarted',
      add.exitCode == 0 && start.exitCode == 0,
      'filterExit=${add.exitCode} startExit=${start.exitCode}',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));

    await engine.activate(
      SessionPlan(
        sessionId: sessionId,
        revision: 1,
        mode: RouteMode.rule,
        tun: true,
        proxy: false,
        lan: true,
        serverId: 'aws-sydney',
      ),
    );
    final a1 = await resolve(
      '-Name $t1 -Type A -DnsOnly -NoHostsFile -QuickTimeout',
    );
    final a2 = await resolve(
      '-Name $t2 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -QuickTimeout',
    );
    final a3 = await resolve(
      '-Name $t3 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -TcpOnly -QuickTimeout',
    );
    rec.check(
      'T11.dns.leak.tunQueriesWereHijacked',
      hasFakeIp(a1) && hasFakeIp(a2) && hasFakeIp(a3),
      'systemFake=${hasFakeIp(a1)} explicitUdpFake=${hasFakeIp(a2)} explicitTcpFake=${hasFakeIp(a3)}',
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final stop1 = await pktmon(['stop']);
    final conv1 = await pktmon(['etl2pcap', etl.path, '--out', pcap.path]);
    final captureOk =
        stop1.exitCode == 0 && conv1.exitCode == 0 && pcap.existsSync();
    rec.check(
      'T11.dns.leak.captureConverted',
      captureOk,
      'stopExit=${stop1.exitCode} convertExit=${conv1.exitCode} pcap=${pcap.existsSync()}',
    );
    final leaked1 = containsToken(pcap, t1);
    final leaked2 = containsToken(pcap, t2);
    final leaked3 = containsToken(pcap, t3);
    rec.check(
      'T11.dns.leak.tunSystemDnsNotOnPhysicalNic',
      captureOk && !leaked1,
      'tokenOnPhysicalNic=$leaked1',
    );
    rec.check(
      'T11.dns.leak.tunExplicitUdp53NotOnPhysicalNic',
      captureOk && !leaked2,
      'tokenOnPhysicalNic=$leaked2',
    );
    rec.check(
      'T11.dns.leak.tunExplicitTcp53NotOnPhysicalNic',
      captureOk && !leaked3,
      'tokenOnPhysicalNic=$leaked3',
    );
    final stop = await engine.stop(sessionId);
    rec.check(
      'T11.recovery.dnsleak.stop',
      stop?.hasPending == false &&
          stop?.coreStopped == true &&
          !paths.journalFile.existsSync(),
      'pending=${stop?.hasPending} coreStopped=${stop?.coreStopped} journal=${paths.journalFile.existsSync()}',
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await pktmon(['filter', 'remove']);

    // Positive control: TUN off, same capture on the physical NIC.
    await pktmon(['filter', 'add', 'phase3dns', '-p', '53']);
    await clearDnsCache();
    final positiveEtl = File(
      '${work.path}${Platform.pathSeparator}positive.etl',
    );
    final positivePcap = File(
      '${work.path}${Platform.pathSeparator}positive.pcapng',
    );
    final start2 = await pktmon([
      'start',
      '--capture',
      '--comp',
      '12',
      '--pkt-size',
      '256',
      '--file-name',
      positiveEtl.path,
      '--file-size',
      '32',
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await resolve('-Name $p1 -Type A -DnsOnly -NoHostsFile -QuickTimeout');
    await resolve(
      '-Name $p2 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -QuickTimeout',
    );
    await resolve(
      '-Name $p3 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -TcpOnly -QuickTimeout',
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final stop2 = await pktmon(['stop']);
    final conv2 = await pktmon([
      'etl2pcap',
      positiveEtl.path,
      '--out',
      positivePcap.path,
    ]);
    final seen1 = containsToken(positivePcap, p1);
    final seen2 = containsToken(positivePcap, p2);
    final seen3 = containsToken(positivePcap, p3);
    rec.check(
      'T11.dns.leak.positiveControl.captured',
      start2.exitCode == 0 &&
          stop2.exitCode == 0 &&
          conv2.exitCode == 0 &&
          seen1 &&
          seen2 &&
          seen3,
      'system=$seen1 explicitUdp=$seen2 explicitTcp=$seen3 '
          'convertExit=${conv2.exitCode}',
    );
  } finally {
    await pktmonStopQuiet();
    await pktmon(['filter', 'remove']);
    try {
      await engine.stop(sessionId);
    } catch (_) {}
  }

  final after = proxy.observe();
  final proxyRestored =
      after.enable?.value == before.enable?.value &&
      after.server?.value == before.server?.value &&
      after.override?.value == before.override?.value;
  rec.check(
    'T11.dns.leak.cleanup.proxyRestored',
    proxyRestored,
    'proxyRestored=$proxyRestored',
  );
  try {
    work.deleteSync(recursive: true);
  } catch (_) {}
  final report = {
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'mode': 'rule',
    'intake': 'tun-only',
    'capture': 'pktmon, component 12 (physical Intel NIC), filter port 53, pkt-size 256',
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
