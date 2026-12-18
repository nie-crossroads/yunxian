import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/control_client.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'phase2_lab_origin.dart';
import 'phase2_supplement_wire.dart';

typedef RecordCheck = void Function(
  String id,
  String name,
  bool ok, [
  String detail,
]);

Future<String> _powershell(
  String script, {
  Map<String, String>? environment,
}) async {
  final result = await Process.run('powershell.exe', [
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    "\$ErrorActionPreference = 'Stop'\n$script",
  ], environment: environment).timeout(const Duration(seconds: 15));
  if (result.exitCode != 0) {
    throw StateError('Windows lab check failed: ${result.stderr}');
  }
  return '${result.stdout}'.trim();
}

Future<bool> isWindowsAdministrator() async =>
    Platform.isWindows &&
    (await _powershell(r'''
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
''')).toLowerCase() ==
        'true';

Future<void> verifyLiveLabNetwork({bool supplement = false}) async {
  if (!await isWindowsAdministrator()) {
    throw StateError(
      'The live data-plane matrix requires an elevated Windows terminal.',
    );
  }
  await _powershell('''
\$lab = @(Get-NetIPAddress -AddressFamily IPv4 -IPAddress '$labClient')
\$defaults = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore)
if (\$lab.Count -ne 1 -or \$defaults.Count -ne 1 -or
    \$defaults[0].InterfaceIndex -ne \$lab[0].InterfaceIndex -or
    \$defaults[0].NextHop -ne '$labGateway') {
  throw 'The only IPv4 default route must be the private lab gateway.'
}
\$ipv6 = @(Get-NetRoute -AddressFamily IPv6 -DestinationPrefix '::/0' -PolicyStore ActiveStore -ErrorAction SilentlyContinue)
${supplement ? '''
\$client6 = @(Get-NetIPAddress -AddressFamily IPv6 -IPAddress '$labIPv6Client')
if (\$client6.Count -ne 1 -or \$client6[0].InterfaceIndex -ne \$lab[0].InterfaceIndex -or
    \$ipv6.Count -ne 1 -or \$ipv6[0].NextHop -ne '$labIPv6Gateway' -or
    \$ipv6[0].InterfaceIndex -ne \$lab[0].InterfaceIndex) {
  throw 'The only IPv6 default route must be the private lab gateway.'
}
\$route6 = @(Find-NetRoute -RemoteIPAddress '$labIPv6Target' | Where-Object { \$_.PSObject.Properties['NextHop'] })
if (\$route6.Count -ne 1 -or \$route6[0].NextHop -ne '$labIPv6Gateway') {
  throw 'The IPv6 test target must use the private lab gateway.'
}
''' : '''
if (\$ipv6.Count -ne 0) {
  throw 'Remove the IPv6 default route from this isolated lab.'
}
'''}
foreach (\$address in @('$labChina', '$labOther')) {
  \$route = @(Find-NetRoute -RemoteIPAddress \$address | Where-Object { \$_.PSObject.Properties['NextHop'] })
  if (\$route.Count -ne 1 -or \$route[0].NextHop -ne '$labGateway' -or
      \$route[0].InterfaceIndex -ne \$lab[0].InterfaceIndex) {
    throw 'The target has an unexpected route outside the lab gateway.'
  }
}
''');
  final settings = SystemProxyAdapter(WindowsRegistryStore()).observe();
  if (settings.hasEnabledProxy || settings.hasAutoConfig) {
    throw StateError(
      'Disable the manual proxy and PAC in the disposable Windows profile.',
    );
  }
}

Future<String> _labDnsSettings() => _powershell('''
\$nic = Get-NetIPAddress -IPAddress '$labClient' -AddressFamily IPv4
Get-DnsClientServerAddress -InterfaceIndex \$nic.InterfaceIndex |
  Sort-Object AddressFamily | Select-Object AddressFamily,ServerAddresses | ConvertTo-Json -Compress
''');

void _expect(bool condition, String detail) {
  if (!condition) throw StateError(detail);
}

Future<String?> _systemProxy(Uri destination, int? expectedPort) async {
  final resolved = await _powershell(
    r'''
$target = [Uri]$env:YUNXIAN_LAB_PROBE_URL
$settings = [System.Net.WebRequest]::GetSystemWebProxy()
if ($settings.IsBypassed($target)) { 'DIRECT' } else { $settings.GetProxy($target).AbsoluteUri }
''',
    environment: {'YUNXIAN_LAB_PROBE_URL': destination.toString()},
  );
  if (expectedPort == null) {
    _expect(
      resolved == 'DIRECT',
      'Expected Windows proxy discovery to return DIRECT, got $resolved',
    );
    return null;
  }
  final proxy = Uri.tryParse(resolved);
  _expect(
    proxy?.host == '127.0.0.1' && proxy?.port == expectedPort,
    'Windows proxy discovery did not select the running lab kernel: $resolved',
  );
  return 'PROXY 127.0.0.1:$expectedPort';
}

List<Map> _connections(Map<String, dynamic> snapshot) =>
    (snapshot['connections'] as List? ?? const []).whereType<Map>().toList();

int _downloadTotal(Map<String, dynamic> snapshot) =>
    (snapshot['downloadTotal'] as num).toInt();

Future<String> _probe({
  required Uri url,
  required String marker,
  String? proxy,
  ControlClient? control,
  String? inbound,
  String? rule,
  Future<void> Function()? whileOpen,
}) async {
  final before = await control?.connections();
  final oldIds = before == null
      ? const <Object?>{}
      : _connections(before).map((item) => item['id']).toSet();
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 7)
    ..findProxy = (_) => proxy ?? 'DIRECT';
  StreamIterator<String>? lines;
  const timeout = Duration(seconds: 16);
  try {
    final req = await client.getUrl(url).timeout(timeout);
    req.persistentConnection = false;
    final res = await req.close().timeout(timeout);
    _expect(res.statusCode == 200, '$url returned HTTP ${res.statusCode}');
    lines = StreamIterator(
      res.transform(utf8.decoder).transform(const LineSplitter()),
    );
    _expect(await lines.moveNext().timeout(timeout), '$url returned no body');
    final body = lines.current;
    final prefix = '$marker|${url.path}|';
    _expect(
      body.startsWith(prefix) && body.length == prefix.length + labPayloadBytes,
      '$url did not return the $marker origin marker and full payload',
    );
    if (control == null || before == null) return marker;

    final active = await control.connections();
    final matching = _connections(active).where((item) {
      final metadata = item['metadata'];
      return metadata is Map &&
          !oldIds.contains(item['id']) &&
          metadata['destinationIP'] == url.host &&
          '${metadata['destinationPort']}' == '${url.port}';
    }).toList();
    _expect(
      matching.length == 1,
      '$url should have one new kernel connection, got ${matching.length}',
    );
    final tracked = matching.single;
    final metadata = tracked['metadata'] as Map;
    final host = '${metadata['host'] ?? ''}';
    _expect(
      host.isEmpty || host == url.host,
      '$url connection used a domain: $host',
    );
    final payload = '${tracked['rulePayload']}'.toUpperCase();
    final expectedRule = rule == 'GeoIP' ? '$rule(CN)' : rule;
    final actualRule = tracked['rule'] == 'GeoIP'
        ? 'GeoIP($payload)'
        : '${tracked['rule']}';
    final chain = tracked['chains'] as List? ?? const [];
    final outbound = marker == 'EXIT' ? 'YUNXIAN-EXIT' : 'DIRECT';
    _expect(
      metadata['type'] == inbound &&
          actualRule == expectedRule &&
          chain.contains(outbound),
      '$url expected $inbound/$expectedRule/$outbound, got ${metadata['type']}/$actualRule/$chain',
    );
    // Allow HTTP framing, but a second copy of the test payload must fail.
    final downloaded = _downloadTotal(active) - _downloadTotal(before);
    _expect(
      downloaded >= labPayloadBytes && downloaded < labPayloadBytes + 4096,
      '$url unexpected kernel byte delta: $downloaded',
    );

    if (whileOpen != null) {
      await whileOpen();
      final stillOpen = await control.connections();
      _expect(
        _connections(stillOpen).any((item) => item['id'] == tracked['id']),
        '$url surviving TCP connection disappeared during the switch',
      );
      _expect(
        await lines.moveNext().timeout(timeout) &&
            lines.current == 'END|${url.path}',
        '$url surviving TCP response was interrupted',
      );
      _expect(
        _downloadTotal(stillOpen) >= _downloadTotal(active),
        'The kernel counter reset',
      );
    }
    return '$inbound/$actualRule/$marker/$downloaded bytes';
  } finally {
    client.close(force: true);
    await lines?.cancel();
  }
}

Future<String> smokeLabProbe(ControlClient control, int port) => _probe(
  url: Uri.parse('http://$labOther:$labPort/lab/proxy-smoke'),
  marker: 'EXIT',
  proxy: 'PROXY 127.0.0.1:$port',
  control: control,
  inbound: 'HTTP',
  rule: 'Match',
);

typedef WithLabWireGuardPeer = Future<void> Function(
  Future<void> Function(
    String Function() evidence,
    bool Function() reachedHealth,
  ),
);

// The negative control uses the production startup path and changes only the
// strict-route field in the TUN enable request. The fixed group never overrides it.
class _StrictRouteOffControl extends ControlClient {
  _StrictRouteOffControl({required super.port, required super.secret});

  @override
  Future<void> patchConfigs(Map<String, Object?> patch) {
    final tun = patch['tun'];
    if (tun is Map && tun['enable'] == true) {
      return super.patchConfigs({
        ...patch,
        'tun': {...Map<String, Object?>.from(tun), 'strict-route': false},
      });
    }
    return super.patchConfigs(patch);
  }
}

/// Checks a separate dual-stack lab profile. The original IPv4 TCP matrix
/// continues to use its IPv4-only preflight and report.
Future<void> runSupplementDataPlane(
  AppPaths paths,
  RecordCheck check, {
  bool compareStrictRoute = false,
  Iterable<RouteMode> modes = RouteMode.values,
  WithLabWireGuardPeer? withIsolatedPeer,
}) async {
  final proxy = SystemProxyAdapter(WindowsRegistryStore());
  final original = proxy.observe();
  final originalDns = await _labDnsSettings();
  final stamp = DateTime.now().microsecondsSinceEpoch;
  var count = 0;
  String token() => 'supplement-$stamp-${++count}';
  Uri httpProbe(String address) => Uri(
    scheme: 'http',
    host: address,
    port: labPort,
    path: '/lab/${token()}',
  );

  Future<int> observedDns(String name) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.getUrl(
        Uri.parse('http://$labGateway:$labPort/dns-count/$name'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      _expect(response.statusCode == 200, 'DNS sentinel observer unavailable');
      return int.parse(
        await response
            .transform(utf8.decoder)
            .join()
            .timeout(const Duration(seconds: 5)),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<({String address, int observed})> dnsProbe(
    String client, {
    bool observeDelayedQuery = false,
  }) async {
    final name = '${token()}.example';
    final id = count & 65535;
    final String address;
    if (client == 'windows') {
      address = await _powershell('''
Resolve-DnsName -Name '$name.' -Type A -DnsOnly -NoHostsFile -QuickTimeout |
  Where-Object IPAddress | Select-Object -First 1 -ExpandProperty IPAddress
''');
    } else {
      final query = dnsQuery(name, id);
      final packet = client == 'tcp53'
          ? await exchangeTcpDns(labOther, query)
          : await exchangeUdp(labOther, 53, query);
      address = firstDnsA(packet, id);
    }
    if (observeDelayedQuery) {
      // Windows may finish parallel requests after the first answer returns.
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    return (address: address, observed: await observedDns(name));
  }

  Future<String> udpProbe(
    String address,
    String marker, [
    ControlClient? control,
  ]) async {
    final payload = token();
    final before = control == null ? null : await control.connections();
    final bytes = await exchangeUdp(address, labUdpPort, ascii.encode(payload));
    _expect(
      ascii.decode(bytes) == '$marker|$payload',
      'UDP reply on $address did not come from $marker',
    );
    if (control != null && before != null) {
      final after = await control.connections();
      final alreadyOpen = _connections(before)
          .map((item) => item['id'])
          .toSet();
      final matching = _connections(after).where((item) {
        final metadata = item['metadata'];
        return metadata is Map &&
            !alreadyOpen.contains(item['id']) &&
            metadata['network'] == 'udp' &&
            metadata['destinationIP'] == address &&
            '${metadata['destinationPort']}' == '$labUdpPort';
      }).toList();
      _expect(
        matching.length == 1,
        'Expected exactly one new UDP tracker for $address',
      );
      final connection = matching.single;
      final metadata = connection['metadata'] as Map;
      final outbound = marker == 'EXIT' ? 'YUNXIAN-EXIT' : 'DIRECT';
      _expect(
        metadata['type'] == 'Tun' &&
            (connection['chains'] as List).contains(outbound),
        'UDP did not enter TUN and use $outbound',
      );
    }
    return '$address $marker echoed the probe token';
  }

  Future<void> record(
    String id,
    String description,
    Future<String> Function() run,
  ) async {
    try {
      check(id, description, true, await run());
    } catch (error) {
      check(id, description, false, '$error');
    }
  }

  await _probe(url: httpProbe(labIPv6Target), marker: 'DIRECT');
  for (final ip in [labOther, labIPv6Target]) {
    await udpProbe(ip, 'DIRECT');
  }
  const dnsClients = ['udp53', 'tcp53', 'windows'];
  Future<void> verifyDirectDns() async {
    for (final client in dnsClients) {
      final answer = await dnsProbe(client);
      _expect(
        answer.address == dnsSentinelAnswer && answer.observed >= 1,
        'Without TUN the reachable DNS sentinel did not answer and record $client',
      );
    }
  }

  await verifyDirectDns();
  check(
    'extra.baseline',
    'IPv6 TCP, IPv4/IPv6 UDP and the direct DNS sentinel reachable before takeover',
    true,
  );

  var session = 800;
  Future<void> scenario(
    RouteMode mode,
    bool dual, {
    required bool strictRoute,
    String Function()? exitEvidence,
    bool Function()? reachedExitHealth,
  }) async {
    final id = ++session;
    late ControlClient control;
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: proxy,
      clientFactory: (port, secret) => control = strictRoute
          ? ControlClient(port: port, secret: secret)
          : _StrictRouteOffControl(port: port, secret: secret),
    );
    final label = '${dual ? 'dual' : 'tun-only'}.${mode.name}';
    final arm = strictRoute ? 'on' : 'off';
    final marker = mode == RouteMode.direct ? 'DIRECT' : 'EXIT';
    try {
      await engine.activate(
        SessionPlan(
          sessionId: id,
          revision: 1,
          mode: mode,
          tun: true,
          proxy: dual,
          lan: true,
        ),
      );
      if (reachedExitHealth != null && exitEvidence != null) {
        _expect(
          reachedExitHealth(),
          'WireGuard verification did not reach the isolated health origin',
        );
        check(
          'dns-ab.exit.$arm.$label',
          'WireGuard exit health reached via Mihomo',
          true,
          exitEvidence(),
        );
      }
      if (compareStrictRoute) {
        final tun = (await control.configs())['tun'];
        // Mihomo omits the strict-route JSON property when it is false.
        _expect(
          tun is Map &&
              tun['enable'] == true &&
              (tun['strict-route'] == true) == strictRoute,
          'Effective strict-route did not match $strictRoute: $tun',
        );
        await record(
          'dns-ab.$arm.$label',
          strictRoute
              ? 'Strict routing blocks the Windows DNS bypass'
              : 'Control group reproduces the Windows DNS bypass',
          () async {
            final dns = await dnsProbe('windows', observeDelayedQuery: true);
            final evidence =
                'strict-route=$strictRoute; answer=${dns.address}; sentinel-hits=${dns.observed}';
            _expect(
              dns.address.startsWith('198.18.') &&
                  (strictRoute ? dns.observed == 0 : dns.observed > 0),
              evidence,
            );
            return evidence;
          },
        );
        if (!strictRoute) return;
      }
      await record(
        'extra.ipv6-tcp.$label',
        'IPv6 TCP via TUN and expected outbound',
        () => _probe(
          url: httpProbe(labIPv6Target),
          marker: marker,
          control: control,
          inbound: 'Tun',
          rule: 'Match',
        ),
      );
      for (final (family, ip) in [
        ('ipv4', labOther),
        ('ipv6', labIPv6Target),
      ]) {
        await record(
          'extra.udp-$family.$label',
          'UDP via TUN and expected outbound',
          () => udpProbe(ip, marker, control),
        );
      }
      for (final client in dnsClients) {
        if (compareStrictRoute && client == 'windows') continue;
        await record('extra.dns-$client.$label', 'DNS intercepted without a direct query to the reachable sentinel', () async {
          final dns = await dnsProbe(client);
          _expect(
            dns.address.startsWith('198.18.') && dns.observed == 0,
            'Expected TUN fake-IP and zero direct queries; answer=${dns.address}, hits=${dns.observed}',
          );
          return 'fake-ip=${dns.address}; direct sentinel hits=0';
        });
      }
    } catch (error) {
      check(
        compareStrictRoute ? 'dns-ab.start.$arm.$label' : 'extra.start.$label',
        'Supplement session started',
        false,
        [
          '$error',
          if (error is EngineFailure && error.cause != null)
            'cause=${error.cause}',
          if (exitEvidence != null) exitEvidence(),
        ].join('; '),
      );
    } finally {
      final cleanup = await engine.stop(id);
      final settings = proxy.observe();
      _expect(
        cleanup?.hasPending != true &&
            !await paths.journalFile.exists() &&
            settings.enable == original.enable &&
            settings.server == original.server &&
            settings.override == original.override,
        'Recovery still pending after $label',
      );
      await verifyLiveLabNetwork(supplement: true);
      _expect(
        await _labDnsSettings() == originalDns,
        'Physical adapter DNS settings changed after $label',
      );
      await verifyDirectDns();
      check(
        compareStrictRoute
            ? 'dns-ab.restore.$arm.$label'
            : 'extra.restore.$label',
        'Proxy, lab routes, physical DNS and direct query restored',
        true,
      );
    }
  }

  // Pair each old setting with the production setting on the same topology.
  for (final mode in modes) {
    for (final dual in [false, true]) {
      for (final strictRoute in compareStrictRoute ? [false, true] : [true]) {
        if (mode != RouteMode.direct && withIsolatedPeer != null) {
          await withIsolatedPeer(
            (evidence, reachedHealth) => scenario(
              mode,
              dual,
              strictRoute: strictRoute,
              exitEvidence: evidence,
              reachedExitHealth: reachedHealth,
            ),
          );
        } else {
          await scenario(mode, dual, strictRoute: strictRoute);
        }
      }
    }
  }
}

Future<void> runLiveDataPlane(AppPaths paths, RecordCheck check) async {
  final registry = WindowsRegistryStore();
  final systemProxy = SystemProxyAdapter(registry);
  final original = systemProxy.observe();
  var next = 0;
  Uri probeUrl(String address, {bool hold = false}) => Uri(
    scheme: 'http',
    host: address,
    port: labPort,
    path: '/lab/${DateTime.now().microsecondsSinceEpoch}-${++next}',
    query: hold ? 'hold=1' : null,
  );

  for (final address in [labChina, labOther]) {
    final url = probeUrl(address);
    await _systemProxy(url, null);
    await _probe(url: url, marker: 'DIRECT');
  }
  check(
    'T08.lab-origin',
    'Both IP literals reach the isolated direct origin before takeover',
    true,
  );

  var session = 700;
  Future<void> scenario(
    RouteMode mode, {
    required bool proxy,
    bool? keepProxy,
  }) async {
    final scenarioId = ++session;
    final id = keepProxy == null
        ? 'T07.${proxy ? 'dual' : 'tun-only'}.${mode.name}'
        : 'T07.continuity.keep-${keepProxy ? 'proxy' : 'tun'}';
    final description = keepProxy == null
        ? 'Mode and both client types route exactly once through the expected input and exit'
        : 'Removing one input preserves the other TCP connection, kernel and counters';
    late ControlClient control;
    final engine = WindowsNetworkEngine(
      paths: paths,
      proxy: systemProxy,
      clientFactory: (port, secret) =>
          control = ControlClient(port: port, secret: secret),
    );
    final ready = <EngineReadyEvent>[];
    final listener = engine.events
        .where((event) => event is EngineReadyEvent)
        .cast<EngineReadyEvent>()
        .listen(ready.add);
    final results = <String>[];
    try {
      await engine.activate(
        SessionPlan(
          sessionId: scenarioId,
          revision: 1,
          mode: mode,
          tun: true,
          proxy: proxy,
          lan: true,
        ),
      );
      final journal = RecoveryJournal(paths.journalFile);
      final active = (await journal.load())!;
      _expect(
        active.tunActive && ready.last.effectiveProxy == proxy,
        'Unexpected active input state',
      );
      _expect(
        systemProxy.observe().hasEnabledProxy == proxy,
        'Unexpected Windows proxy state',
      );

      String marker(String address) =>
          mode == RouteMode.direct ||
              (mode == RouteMode.rule && address == labChina)
          ? 'DIRECT'
          : 'EXIT';
      String rule(String address) =>
          mode == RouteMode.rule && address == labChina ? 'GeoIP' : 'Match';

      if (keepProxy == null) {
        for (final address in [labChina, labOther]) {
          for (final followsProxy in [false, true]) {
            final url = probeUrl(address);
            final selected = followsProxy
                ? await _systemProxy(url, proxy ? active.mixedPort : null)
                : null;
            final result = await _probe(
              url: url,
              marker: marker(address),
              proxy: selected,
              control: control,
              inbound: selected == null ? 'Tun' : 'HTTP',
              rule: rule(address),
            );
            results.add(
              '${address == labChina ? 'CN' : 'non-CN'} '
              '${followsProxy ? 'system-proxy' : 'direct-client'}=$result',
            );
          }
        }
        if (mode == RouteMode.rule) {
          check(
            'T08.geoip-cn.${proxy ? 'dual' : 'tun-only'}',
            'CN IP literal matched GeoIP(CN) and reached the direct origin',
            true,
          );
        }
      } else {
        final url = probeUrl(labOther, hold: true);
        results.add(
          await _probe(
            url: url,
            marker: marker(labOther),
            control: control,
            proxy: keepProxy ? await _systemProxy(url, active.mixedPort) : null,
            inbound: keepProxy ? 'HTTP' : 'Tun',
            rule: rule(labOther),
            whileOpen: () async {
              final oldController = control;
              await engine.activate(
                SessionPlan(
                  sessionId: scenarioId,
                  revision: 2,
                  mode: mode,
                  tun: !keepProxy,
                  proxy: keepProxy,
                  lan: true,
                ),
              );
              final updated = (await journal.load())!;
              _expect(
                identical(control, oldController) &&
                    updated.core?.pid == active.core?.pid,
                'Kernel restarted while removing an input',
              );
              _expect(
                updated.tunActive == !keepProxy &&
                    systemProxy.observe().hasEnabledProxy == keepProxy &&
                    ready.last.revision == 2 &&
                    ready.last.intakeWarning == null &&
                    ready.last.effectiveTun == !keepProxy &&
                    ready.last.effectiveProxy == keepProxy,
                'Input was not removed or the retained input is not ready',
              );
            },
          ),
        );
        final urlAfter = probeUrl(labOther);
        results.add(
          await _probe(
            url: urlAfter,
            marker: marker(labOther),
            control: control,
            proxy: await _systemProxy(
              urlAfter,
              keepProxy ? active.mixedPort : null,
            ),
            inbound: keepProxy ? 'HTTP' : 'Tun',
            rule: rule(labOther),
          ),
        );
      }
      check(id, description, true, results.join('; '));
    } catch (error) {
      check(id, description, false, '${results.join('; ')} $error');
      if (keepProxy == null && mode == RouteMode.rule) {
        check(
          'T08.geoip-cn.${proxy ? 'dual' : 'tun-only'}',
          'CN IP literal data plane',
          false,
          '$error',
        );
      }
    } finally {
      await listener.cancel();
      final cleanup = await engine.stop(scenarioId);
      final current = systemProxy.observe();
      if (cleanup?.hasPending == true ||
          current.enable != original.enable ||
          current.server != original.server ||
          current.override != original.override ||
          await paths.journalFile.exists()) {
        throw StateError(
          'Cleanup failed after $id; stop the matrix and inspect ${paths.journalFile.path}',
        );
      }
    }
  }

  for (final mode in RouteMode.values) {
    await scenario(mode, proxy: false);
    await scenario(mode, proxy: true);
  }
  await scenario(RouteMode.rule, proxy: true, keepProxy: false);
  await scenario(RouteMode.rule, proxy: true, keepProxy: true);
  await verifyLiveLabNetwork();
  check(
    'T09.lab-network-restored',
    'Lab routing and system proxy restored after the live cases',
    true,
  );
}
