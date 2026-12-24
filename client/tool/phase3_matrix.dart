// Phase-3 live acceptance for the system-proxy entry against a real AWS
// WireGuard server. Run from client/ with the user's ordinary app data:
//
//   dart run tool/phase3_matrix.dart --server-ip=3.107.49.112 \
//     --local-ip=<current direct public IPv4> --lan-ip=192.168.3.2 \
//     --report=../tool/phase3_matrix_report.json
//
// The script changes the current user's system proxy only while each mode is
// active and checks that the exact original values are restored afterwards.
// It never prints private keys, controller secrets or server profile secrets.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

class Recorder {
  final List<Map<String, Object?>> entries = [];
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

class CurlResult {
  CurlResult(this.exitCode, this.body, this.status);
  final int exitCode;
  final String body;
  final int status;

  String get trimmed => body.trim();
  String? get ip =>
      RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b').firstMatch(body)?.group(0);
}

Future<CurlResult> curl(List<String> args) async {
  final result = await Process.run(
    'curl.exe',
    ['-sS', ...args, '-w', '\n__HTTP__%{http_code}'],
    stdoutEncoding: null,
    stderrEncoding: null,
  );
  // Responses from Chinese echo sites are UTF-8. Decoding through the
  // Windows ANSI code page can consume the first digit following a full-width
  // character, so decode the raw bytes explicitly.
  final out = utf8.decode(result.stdout as List<int>, allowMalformed: true);
  final marker = RegExp(r'__HTTP__(\d+)').firstMatch(out);
  final body = marker == null ? out : out.substring(0, marker.start);
  return CurlResult(
    result.exitCode,
    body,
    int.tryParse(marker?.group(1) ?? '') ?? 0,
  );
}

String? arg(List<String> args, String name) {
  for (final a in args) {
    if (a.startsWith('--$name=')) return a.substring(name.length + 3);
  }
  return null;
}

List<String> rules() => ['rule', 'global', 'direct'];

Future<void> main(List<String> args) async {
  final reportPath = arg(args, 'report') ?? '../tool/phase3_matrix_report.json';
  final intake = arg(args, 'intake') ?? 'proxy';
  if (!const ['proxy', 'tun', 'both'].contains(intake)) {
    stderr.writeln('--intake must be proxy, tun or both');
    exitCode = 2;
    return;
  }
  final usesTun = intake != 'proxy';
  final usesProxy = intake != 'tun';
  final localIp = arg(args, 'local-ip');
  final serverIp = arg(args, 'server-ip');
  final lanIp = arg(args, 'lan-ip');
  if (localIp == null || serverIp == null || lanIp == null) {
    stderr.writeln('--local-ip, --server-ip and --lan-ip are required');
    exitCode = 2;
    return;
  }
  final modes = (arg(args, 'modes') ?? 'rule,global,direct')
      .split(',')
      .where((m) => m.isNotEmpty)
      .toList();

  final rec = Recorder();
  final diag = <String, Object?>{};
  final paths = AppPaths.resolve();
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

  final adapterWasUpBefore = await yunxianUp();

  final lanServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
  lanServer.listen((request) async {
    request.response
      ..statusCode = HttpStatus.ok
      ..write('yunxian-lan-ok');
    await request.response.close();
  });
  final lanPort = lanServer.port;

  final engine = WindowsNetworkEngine(
    paths: paths,
    proxy: proxy,
    journal: RecoveryJournal(paths.journalFile),
    keyStore: FileDeviceKeyStore(directory: paths.keysDir),
    servers: JsonServerRepository(paths.serversFile),
    exitProbeTimeout: const Duration(seconds: 15),
  );
  TrafficSnapshot? latestTraffic;
  final events = engine.events.listen((event) {
    if (event is EngineTrafficEvent) latestTraffic = event.traffic;
  });

  int session = 500;
  final activationLog = <String>[];
  Future<void> activate(String mode, {bool lan = true}) async {
    await engine.activate(
      SessionPlan(
        sessionId: ++session,
        revision: 1,
        mode: switch (mode) {
          'global' => RouteMode.global,
          'direct' => RouteMode.direct,
          _ => RouteMode.rule,
        },
        tun: usesTun,
        proxy: usesProxy,
        lan: lan,
        serverId: 'aws-sydney',
      ),
    );
  }

  Future<void> activateWithRetry(String mode, {bool lan = true}) async {
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        await activate(mode, lan: lan);
        activationLog.add('$mode lan=$lan attempt=$attempt');
        return;
      } on EngineFailure catch (failure) {
        if (attempt == 3 || !failure.retryable) rethrow;
        stdout.writeln(
          'activate $mode lan=$lan attempt $attempt failed '
          '(${failure.code.name}); retrying',
        );
        activationLog.add(
          '$mode lan=$lan attempt=$attempt failed=${failure.code.name}',
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
  }

  Future<RecoveryReport?> stop() => engine.stop(session);

  bool restored() {
    final o = proxy.observe();
    return o.enable?.value == before['ProxyEnable'] &&
        o.server?.value == before['ProxyServer'] &&
        o.override?.value == before['ProxyOverride'];
  }

  List<String> newLines(List<String> old) {
    final current = engine.diagnosticsLog;
    final seen = old.toSet();
    return current.where((line) => !seen.contains(line)).toList();
  }

  String? ruleLine(List<String> lines, String token) {
    for (final line in lines.reversed) {
      if (line.contains(token) &&
          (line.contains(' match ') || line.contains('(match '))) {
        return line;
      }
    }
    return null;
  }

  try {
    for (final mode in modes) {
      stdout.writeln(
        '\n=== intake=$intake mode=$mode tun=$usesTun proxy=$usesProxy ===',
      );
      final sw = Stopwatch()..start();
      var activated = false;
      try {
        await activateWithRetry(mode);
        activated = true;
      } on EngineFailure catch (failure) {
        rec.check('T07.$intake.$mode.activate', false, failure.message);
      }
      if (!activated) continue;
      final activateMs = sw.elapsedMilliseconds;
      var port = (await engine.journal.load())?.mixedPort;
      final active = proxy.observe();
      final tunUp = usesTun ? await yunxianUp() : false;
      final tunRoute = usesTun ? await yunxianDefaultRoute() : false;
      final proxyActiveOk = usesProxy
          ? active.enable?.value == 1 &&
                active.server?.value == '127.0.0.1:$port' &&
                active.override?.value == defaultProxyBypass
          : restored();
      final tunOk = !usesTun || (tunUp && tunRoute);
      rec.check(
        'T07.$intake.$mode.activate',
        port != null && activateMs < 25000 && proxyActiveOk && tunOk,
        'activateMs=$activateMs mixedPort=$port tunUp=$tunUp '
            'tunDefaultRoute=$tunRoute '
            'ProxyEnable=${active.enable?.value} '
            'ProxyServerMatches=${active.server?.value == '127.0.0.1:$port'} '
            'proxyActiveOk=$proxyActiveOk tunOk=$tunOk',
      );

      // System-proxy-aware client (Windows PowerShell 5.1 -> WinINET).
      var old = engine.diagnosticsLog.toList();
      final wininet = await Process.run('powershell.exe', [
        '-NoProfile',
        '-Command',
        r"$ErrorActionPreference='Stop'; (Invoke-WebRequest -UseBasicParsing -TimeoutSec 25 https://checkip.amazonaws.com).Content.Trim()",
      ]);
      final wininetText = '${wininet.stdout}'.trim();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final wininetLines = newLines(old);
      final wininetRule = ruleLine(wininetLines, 'checkip.amazonaws.com');
      final expectedSystemOutbound = mode == 'direct'
          ? 'DIRECT'
          : 'YUNXIAN-EXIT';
      final expectedSystemIp = mode == 'direct' ? localIp : serverIp;
      // TUN traffic reaches Mihomo from the tunnel address 198.18.0.1; HTTP
      // inbound connections come from the local proxy listener 127.0.0.1.
      final expectedSystemSource = intake == 'tun'
          ? '198.18.0.1:'
          : '127.0.0.1:';
      rec.check(
        'T07.$intake.$mode.systemProxyClient',
        wininet.exitCode == 0 &&
            wininetText == expectedSystemIp &&
            (wininetRule?.contains(expectedSystemSource) ?? false) &&
            (wininetRule?.contains('using $expectedSystemOutbound') ?? false),
        'exitMatches=${wininetText == expectedSystemIp} '
            'ruleSourceOk=${wininetRule?.contains(expectedSystemSource) == true} '
            'outbound=$expectedSystemOutbound '
            'http=${wininet.exitCode}',
      );

      // Client that ignores the system proxy: in proxy-only mode it must bypass
      // the app; with TUN it must be captured by the tunnel.
      old = engine.diagnosticsLog.toList();
      final direct = await curl([
        '--noproxy',
        '*',
        '--max-time',
        '15',
        'https://checkip.amazonaws.com',
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 350));
      final directLines = newLines(old);
      final directRule = ruleLine(directLines, 'checkip.amazonaws.com');
      if (intake == 'proxy') {
        rec.check(
          'T07.proxy.$mode.bypassClientNotIntercepted',
          direct.exitCode == 0 &&
              direct.trimmed == localIp &&
              directRule == null,
          'directExitMatches=${direct.trimmed == localIp} '
              'noKernelLine=${directRule == null} http=${direct.exitCode}',
        );
      } else {
        final bypassIp = mode == 'direct' ? localIp : serverIp;
        final bypassOutbound = mode == 'direct' ? 'DIRECT' : 'YUNXIAN-EXIT';
        final bypassRuleOk =
            directRule != null &&
            directRule.contains('198.18.0.1:') &&
            (directRule.contains('using $bypassOutbound') ||
                directRule.contains('dial $bypassOutbound '));
        rec.check(
          'T07.$intake.$mode.bypassClientViaTun',
          direct.exitCode == 0 && direct.trimmed == bypassIp && bypassRuleOk,
          'exitMatches=${direct.trimmed == bypassIp} '
              'tunSource=${directRule?.contains('198.18.0.1:') == true} '
              'outbound=$bypassOutbound http=${direct.exitCode}',
        );
      }

      final proxyArg = usesTun
          ? <String>['--noproxy', '*']
          : <String>['-x', 'http://127.0.0.1:$port'];
      // Targets: id, arguments, expected exit ('local'/'server'), expected rule
      // token and expected outbound.
      final targets = <Map<String, Object>>[
        {
          'id': 'overseas',
          'args': [
            '--max-time',
            '20',
            ...proxyArg,
            'https://checkip.amazonaws.com',
          ],
          'exit': mode == 'direct' ? 'local' : 'server',
          'rule': 'Match',
          'outbound': mode == 'direct' ? 'DIRECT' : 'YUNXIAN-EXIT',
          'token': 'checkip.amazonaws.com',
          'http': 200,
        },
        {
          'id': 'domestic_domain',
          'args': ['--max-time', '20', ...proxyArg, 'https://myip.ipip.net/'],
          'exit': mode == 'global' ? 'server' : 'local',
          'rule': mode == 'rule' ? 'GeoSite(cn)' : 'Match',
          'outbound': mode == 'global' ? 'YUNXIAN-EXIT' : 'DIRECT',
          'token': 'myip.ipip.net',
          'http': 200,
        },
        {
          'id': 'domestic_ip',
          'args': ['--max-time', '20', ...proxyArg, 'http://120.226.74.152/'],
          'exit': mode == 'global' ? 'server' : 'local',
          'rule': mode == 'rule' ? 'GeoIP(cn)' : 'Match',
          'outbound': mode == 'global' ? 'YUNXIAN-EXIT' : 'DIRECT',
          'token': '120.226.74.152',
          'http': 400,
        },
        {
          'id': 'unknown',
          'args': ['--max-time', '4', ...proxyArg, 'http://198.51.100.2/'],
          'exit': mode == 'direct' ? 'local' : 'server',
          'rule': 'Match',
          'outbound': mode == 'direct' ? 'DIRECT' : 'YUNXIAN-EXIT',
          'token': '198.51.100.2',
          'http': 0,
        },
        {
          'id': 'lan',
          'args': [
            '--max-time',
            '12',
            ...proxyArg,
            'http://$lanIp:$lanPort/lan',
          ],
          'exit': 'local',
          // Mihomo logs the rule type as IPCIDR (without the configuration
          // hyphen); the generated rule itself is `IP-CIDR,...,no-resolve`.
          'rule': 'IPCIDR',
          'outbound': 'DIRECT',
          'token': lanIp,
          'http': 200,
        },
      ];
      for (final t in targets) {
        old = engine.diagnosticsLog.toList();
        final r = await curl(t['args'] as List<String>);
        // A failed dial only writes its warning line when Mihomo's dial deadline
        // expires, after curl has already given up. Wait for that line.
        await Future<void>.delayed(
          Duration(milliseconds: t['id'] == 'unknown' ? 1800 : 250),
        );
        final lines = newLines(old);
        final rule = ruleLine(lines, t['token'] as String);
        final sourceToken = usesTun ? '198.18.0.1:' : '127.0.0.1:';
        // The LAN subnet stays on-link, so a TUN session reaches a local LAN
        // server directly via the Windows route without entering Mihomo. That
        // is still the expected "LAN direct" outcome.
        final lanByOsRoute = t['id'] == 'lan' && usesTun && rule == null;
        final ruleOk =
            lanByOsRoute ||
            (rule != null &&
                rule.contains(sourceToken) &&
                rule.contains('match ${t['rule']}') &&
                (rule.contains('using ${t['outbound']}') ||
                    rule.contains('dial ${t['outbound']} ')));
        var exitOk = false;
        if (t['id'] == 'lan') {
          exitOk = r.status == 200 && r.trimmed == 'yunxian-lan-ok';
        } else if (t['id'] == 'overseas' || t['id'] == 'domestic_domain') {
          final ip = r.ip;
          exitOk = ip == (t['exit'] == 'local' ? localIp : serverIp);
        } else if (t['id'] == 'domestic_ip') {
          exitOk = r.status == 400;
        } else {
          exitOk = r.exitCode == 28;
        }
        final statusOk = t['http'] == 0
            ? r.exitCode == 28
            : r.status == t['http'];
        rec.check(
          'T08.$mode.${t['id']}.${t['rule']}',
          ruleOk && exitOk && statusOk,
          'outbound=${t['outbound']} exitCheck=$exitOk status=${r.status} '
              'curl=${r.exitCode} ruleMatched=${rule != null} '
              'sourceOk=${rule?.contains(sourceToken) == true} '
              'osRouteBypass=$lanByOsRoute '
              'exit=${t['exit'] == 'local' ? 'local' : 'server'}',
        );
      }

      final traffic = latestTraffic;
      RecoveryReport? stopReport;
      var stopMs = 0;

      // LAN bypass off: only checked in global mode, where every non-LAN target
      // would otherwise use the server. The LAN target must now be routed to the
      // server and fail from the server.
      if (mode == 'global' && intake == 'proxy') {
        final mainStop = Stopwatch()..start();
        final mainReport = await stop();
        rec.check(
          'T11.recovery.proxy.global.after-matrix',
          restored() &&
              mainReport?.hasPending == false &&
              !paths.journalFile.existsSync(),
          'restored=${restored()} pending=${mainReport?.hasPending} '
              'journal=${paths.journalFile.existsSync()} '
              'stopMs=${mainStop.elapsedMilliseconds}',
        );
        await activateWithRetry('global', lan: false);
        port = (await engine.journal.load())?.mixedPort;
        final offProxyArg = ['-x', 'http://127.0.0.1:$port'];
        old = engine.diagnosticsLog.toList();
        final r = await curl([
          '--max-time',
          '6',
          ...offProxyArg,
          'http://$lanIp:$lanPort/lan',
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        final lines = newLines(old);
        final rule = ruleLine(lines, lanIp);
        final ruleOk =
            rule != null &&
            rule.contains('match Match') &&
            (rule.contains('using YUNXIAN-EXIT') ||
                rule.contains('dial YUNXIAN-EXIT '));
        rec.check(
          'T08.global.lan_off.bypassDisabled',
          ruleOk && !(r.status == 200 && r.trimmed == 'yunxian-lan-ok'),
          'outbound=YUNXIAN-EXIT curl=${r.exitCode} status=${r.status} '
              'ruleMatched=${rule != null} '
              'ruleTokenOk=${rule?.contains('match Match') == true}',
        );
        final offStop = Stopwatch()..start();
        final off = await stop();
        stopReport = off;
        stopMs = offStop.elapsedMilliseconds;
        rec.check(
          'T11.recovery.proxy.global.after-lan-off',
          restored() &&
              off?.hasPending == false &&
              !paths.journalFile.existsSync(),
          'restored=${restored()} pending=${off?.hasPending} journal=${paths.journalFile.existsSync()}',
        );
      } else {
        final stopWatch = Stopwatch()..start();
        stopReport = await stop();
        stopMs = stopWatch.elapsedMilliseconds;
      }

      final tunGone = usesTun ? await waitTunGone() : true;
      rec.check(
        'T11.recovery.$intake.$mode.restore',
        restored() &&
            stopReport?.hasPending == false &&
            !paths.journalFile.existsSync() &&
            stopReport?.coreStopped == true &&
            tunGone,
        'restored=${restored()} pending=${stopReport?.hasPending} '
            'coreStopped=${stopReport?.coreStopped} journalExists=${paths.journalFile.existsSync()} '
            'tunAdapterAndRouteRemoved=$tunGone stopMs=$stopMs',
      );
      rec.check(
        'T11.metering.$intake.$mode.trafficObserved',
        (traffic?.rxTotal ?? 0) > 0 || (traffic?.txTotal ?? 0) > 0,
        'rxTotal=${traffic?.rxTotal} txTotal=${traffic?.txTotal}',
      );
      diag[mode] = {
        'activateMs': activateMs,
        'stopMs': stopMs,
        'mixedPort': port,
        'traffic': {'rxTotal': traffic?.rxTotal, 'txTotal': traffic?.txTotal},
      };
      // Let the kernel exit settle before the next mode changes the registry.
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  } finally {
    try {
      await stop();
    } finally {
      await events.cancel();
      await lanServer.close(force: true);
    }
  }

  // The empty-intake combinations cannot start. This is enforced in the domain
  // model by hasIntake and covered by the controller/widget tests.
  for (final mode in rules()) {
    final state = SessionState(
      tun: false,
      proxy: false,
      mode: switch (mode) {
        'global' => RouteMode.global,
        'direct' => RouteMode.direct,
        _ => RouteMode.rule,
      },
    );
    rec.check('T07.none.$mode.disabled', !state.hasIntake, 'hasIntake=false');
  }

  final report = {
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'intake': intake,
    'platform': Platform.operatingSystem,
    'osVersionAscii': Platform.operatingSystemVersion
        .replaceAll(RegExp(r'[^\x20-\x7E]'), '')
        .replaceAll('"', '')
        .trim(),
    'targets': {
      'serverExit': serverIp,
      'localExitMatchesArgument': true,
      'lanAddress': lanIp,
      'lanServerPort': lanPort,
    },
    // The pre-existing bypass list and proxy address belong to the user's
    // machine configuration; publish only the facts needed to reproduce the
    // check, not their values.
    'before': {
      'proxyWasEnabled': probe.hasEnabledProxy,
      'hadAutoConfig': probe.hasAutoConfig,
      'overrideWasPresent': probe.override != null,
      'tunAdapterWasUp': adapterWasUpBefore,
    },
    'after': {'matchesBeforeExactly': restored()},
    'checks': rec.entries,
    'details': diag,
    'activationLog': activationLog,
    'notExecuted': [
      'T11 IPv6 positive: the AWS instance has no global IPv6 address or default route.',
      if (!usesTun) 'T07 TUN-only/dual-intake rows and TUN DNS checks are recorded separately.',
      'T11 DNS hijack/leak observation and dual-intake continuity are recorded separately.',
    ],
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
