// Live DNS behavior of the TUN intake against the real AWS peer. Runs
// elevated because TUN requires administrator rights.
//
//   dart run tool/phase3_dns.dart --report=../tool/phase3_dns_report.json
//
// It checks explicit UDP/TCP 53 and the Windows system resolver while TUN is
// active (expects Mihomo fake-IP answers in 198.18.0.0/16), then checks after
// disconnect that fresh queries do not get fake-IP answers and that the
// Windows DNS server configuration is unchanged.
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

class Answer {
  Answer(this.exitCode, this.ips, this.text);
  final int exitCode;
  final List<String> ips;
  final String text;
  bool get fake => ips.any((ip) => ip.startsWith('198.18.'));
}

Future<Answer> resolve(String arguments) async {
  final r = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    "\$ErrorActionPreference='SilentlyContinue'; Resolve-DnsName $arguments -ErrorAction SilentlyContinue | Out-String",
  ]);
  final text = '${r.stdout}';
  final ips = RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b')
      .allMatches(text)
      .map((m) => m.group(0)!)
      .toSet()
      .toList();
  return Answer(r.exitCode, ips, text);
}

Future<String> dnsServerConfig() async {
  final r = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    "Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { \$_.ServerAddresses.Count -gt 0 } | Sort-Object InterfaceAlias | ForEach-Object { \$_.InterfaceAlias + '=' + (\$_.ServerAddresses -join ',') } | Out-String",
  ]);
  return '${r.stdout}'.trim();
}

Future<bool> yunxianUp() async {
  final r = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    "try { if ((Get-NetAdapter -Name Yunxian -ErrorAction Stop).Status -eq 'Up') { 'yes' } else { 'no' } } catch { 'no' }",
  ]);
  return '${r.stdout}'.trim().toLowerCase().endsWith('yes');
}

Future<bool> yunxianDefaultRoute() async {
  final r = await Process.run('powershell.exe', [
    '-NoProfile',
    '-Command',
    "\$r = @(Get-NetRoute -ErrorAction SilentlyContinue -DestinationPrefix '0.0.0.0/0' | Where-Object { \$_.InterfaceAlias -eq 'Yunxian' }); if (\$r.Count -gt 0) { 'yes' } else { 'no' }",
  ]);
  return '${r.stdout}'.trim().toLowerCase().endsWith('yes');
}

Future<bool> waitTunGone() async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < const Duration(seconds: 3)) {
    if (!await yunxianUp() && !await yunxianDefaultRoute()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  return false;
}

String tag() => DateTime.now().microsecondsSinceEpoch.toRadixString(16);

Future<void> main(List<String> args) async {
  String? arg(String name) {
    for (final a in args) {
      if (a.startsWith('--$name=')) return a.substring(name.length + 3);
    }
    return null;
  }

  final reportPath = arg('report') ?? '../tool/phase3_dns_report.json';
  final paths = AppPaths.resolve();
  final registry = WindowsRegistryStore();
  final proxy = SystemProxyAdapter(registry);
  final before = proxy.observe();
  if (before.hasEnabledProxy || before.hasAutoConfig) {
    stderr.writeln('A system proxy is already active; disable it first.');
    exitCode = 3;
    return;
  }
  final dnsBefore = await dnsServerConfig();
  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: proxy,
    journal: RecoveryJournal(paths.journalFile),
    keyStore: FileDeviceKeyStore(directory: paths.keysDir),
    servers: JsonServerRepository(paths.serversFile),
    exitProbeTimeout: const Duration(seconds: 15),
  );
  const sessionId = 94001;
  final rec = Rec();
  try {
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
    rec.check(
      'T11.dns.tun.active',
      await yunxianUp() && await yunxianDefaultRoute(),
      'adapterUp=${await yunxianUp()} defaultRoute=${await yunxianDefaultRoute()}',
    );

    final d1 = 'p3-${tag()}.yunxian-test.invalid';
    final explicitUdp = await resolve(
      '-Name $d1 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -QuickTimeout',
    );
    rec.check(
      'T11.dns.tun.explicit-udp53.fakeIp',
      explicitUdp.fake,
      'fakeIp=${explicitUdp.fake} ips=${explicitUdp.ips.join(',')} exit=${explicitUdp.exitCode}',
    );
    final d2 = 'p3-${tag()}.yunxian-test.invalid';
    final explicitTcp = await resolve(
      '-Name $d2 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -TcpOnly -QuickTimeout',
    );
    rec.check(
      'T11.dns.tun.explicit-tcp53.fakeIp',
      explicitTcp.fake,
      'fakeIp=${explicitTcp.fake} ips=${explicitTcp.ips.join(',')} exit=${explicitTcp.exitCode}',
    );
    final d3 = 'p3-${tag()}.yunxian-test.invalid';
    final systemPath = await resolve(
      '-Name $d3 -Type A -DnsOnly -NoHostsFile -QuickTimeout',
    );
    rec.check(
      'T11.dns.tun.windows-system.fakeIp',
      systemPath.fake,
      'fakeIp=${systemPath.fake} ips=${systemPath.ips.join(',')} exit=${systemPath.exitCode}',
    );
    final d4 = 'p3-${tag()}.yunxian-test.invalid';
    final foreignUdp = await resolve(
      '-Name $d4 -Type A -DnsOnly -NoHostsFile -Server 1.1.1.1 -QuickTimeout',
    );
    rec.check(
      'T11.dns.tun.explicit-udp53-foreign.fakeIp',
      foreignUdp.fake,
      'fakeIp=${foreignUdp.fake} ips=${foreignUdp.ips.join(',')} exit=${foreignUdp.exitCode}',
    );

    final stop = await engine.stop(sessionId);
    final tunGone = await waitTunGone();
    rec.check(
      'T11.recovery.dns.stop',
      before.enable?.value == proxy.observe().enable?.value &&
          stop?.hasPending == false &&
          stop?.coreStopped == true &&
          !paths.journalFile.existsSync() &&
          tunGone,
      'pending=${stop?.hasPending} coreStopped=${stop?.coreStopped} '
          'journal=${paths.journalFile.existsSync()} tunGone=$tunGone',
    );
    rec.check(
      'T11.dns.after.disconnect.configUnchanged',
      await dnsServerConfig() == dnsBefore,
      'dnsServersUnchanged=${await dnsServerConfig() == dnsBefore}',
    );

    final d5 = 'p3-${tag()}.yunxian-test.invalid';
    final afterUdp = await resolve(
      '-Name $d5 -Type A -DnsOnly -NoHostsFile -Server 223.5.5.5 -QuickTimeout',
    );
    rec.check(
      'T11.dns.after.disconnect.notFakeIp',
      !afterUdp.fake,
      'fakeIp=${afterUdp.fake} ips=${afterUdp.ips.join(',')} exit=${afterUdp.exitCode}',
    );
    final afterSystem = await resolve(
      '-Name example.com -Type A -DnsOnly -NoHostsFile -QuickTimeout',
    );
    rec.check(
      'T11.dns.after.disconnect.systemResolvesPublic',
      afterSystem.ips.any((ip) => !ip.startsWith('198.18.')),
      'ips=${afterSystem.ips.join(',')} exit=${afterSystem.exitCode}',
    );
    rec.check(
      'T11.dns.after.disconnect.systemFreshNotFake',
      !(await resolve(
        '-Name ${'p3-${tag()}.yunxian-test.invalid'} -Type A -DnsOnly -NoHostsFile -QuickTimeout',
      )).fake,
      'freshSystemQueryNotFake',
    );
  } finally {
    try {
      await engine.stop(sessionId);
    } catch (_) {}
  }

  rec.check(
    'T11.dns.cleanup.proxyRestored',
    proxy.observe().enable?.value == before.enable?.value &&
        proxy.observe().server?.value == before.server?.value &&
        proxy.observe().override?.value == before.override?.value,
    'proxyRestored=true',
  );

  final report = {
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'mode': 'rule',
    'intake': 'tun-only',
    'checks': rec.entries,
    'summary': {'passed': rec.passed, 'failed': rec.failed},
    'note':
        'The fake-IP answers prove requests were handled by Mihomo TUN dns-hijack. '
        'This script does not provide an external controlled upstream observer.',
  };
  final file = File(reportPath);
  await file.parent.create(recursive: true);
  await file.writeAsString(const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln(
    '\nRESULT passed=${rec.passed} failed=${rec.failed} report=${file.absolute.path}',
  );
  exitCode = rec.failed == 0 ? 0 : 1;
}
