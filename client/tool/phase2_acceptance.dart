// Phase-2 acceptance harness for Yunxian (ASCII-only source for legacy shells).
//
// Run from client/:
//   dart run tool/phase2_acceptance.dart --peer=../.cache/wg-peer.exe
//
// Requires client/assets/core and the userspace WireGuard test exit built from
// tool/wg_test_peer. No Oracle account or external server is used.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:yunxian/application/engine.dart';
import 'package:yunxian/domain/engine.dart';
import 'package:yunxian/domain/rules.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/control_client.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/mihomo/mihomo_config.dart';
import 'package:yunxian/infrastructure/platform/recovery_journal.dart';
import 'package:yunxian/infrastructure/platform/system_proxy.dart';
import 'package:yunxian/infrastructure/platform/windows_process.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/storage/rule_repository.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'phase2_lab_origin.dart' as lab;
import 'phase2_geo_missing.dart' show runGeoMissing;
import 'phase2_live_data_plane.dart';
import 'phase2_supplement_wire.dart';

class MemRegistry implements RegistryStore {
  final Map<String, Map<String, RegistryValue>> keys = {};
  int notifications = 0;

  void seed(String subKey, Map<String, RegistryValue> values) =>
      keys[subKey] = Map.of(values);

  @override
  RegistryValue? read(String subKey, String name) => keys[subKey]?[name];

  @override
  void write(String subKey, String name, RegistryValue value) =>
      (keys[subKey] ??= {})[name] = value;

  @override
  void delete(String subKey, String name) => keys[subKey]?.remove(name);

  @override
  void ensureKey(String subKey) => keys.putIfAbsent(subKey, () => {});

  @override
  void deleteTree(String subKey) => keys.remove(subKey);

  @override
  void notifyProxyChanged() => notifications++;
}

class Recorder {
  final List<Map<String, Object?>> entries = [];
  int passed = 0;
  int failed = 0;

  void check(String id, String name, bool ok, [String detail = '']) {
    entries.add({'id': id, 'name': name, 'passed': ok, 'detail': detail});
    if (ok) {
      passed++;
    } else {
      failed++;
    }
    stdout.writeln(
      '${ok ? '[PASS]' : '[FAIL]'} $id - $name${detail.isEmpty ? '' : ': $detail'}',
    );
  }
}

const exitV4 = '198.51.100.2';
const exitV6 = '2001:db8::66:2';
const isolatedExitHealth = '198.51.100.3';
const oldServer = 'old.proxy:3128';

Future<void> main(List<String> args) async {
  String? arg(String name) {
    for (final a in args) {
      if (a.startsWith('--$name=')) return a.substring(name.length + 3);
    }
    return null;
  }

  final cwd = Directory.current.path;
  final repo = cwd.endsWith('client') ? Directory(cwd).parent.path : cwd;
  final coreOverride = arg('core');
  final coreCandidate = coreOverride != null
      ? Directory(coreOverride).absolute
      : ['$cwd/assets/core', '$repo/client/assets/core']
            .map(Directory.new)
            .firstWhere(
              (d) =>
                  File('${d.path}${Platform.pathSeparator}manifest.json')
                      .existsSync(),
              orElse: () => Directory('$cwd/assets/core'),
            )
            .absolute;
  final peerPath =
      arg('peer') ??
      '$repo${Platform.pathSeparator}.cache${Platform.pathSeparator}wg-peer.exe';
  final dnsAbRemaining = args.contains('--strict-route-ab-remaining');
  final wireGuardSmoke = args.contains('--wireguard-fixture-smoke');
  final phase4Rules = args.contains('--phase4-rules');
  final strictRouteAb = args.contains('--strict-route-ab') || dnsAbRemaining;
  final supplement = args.contains('--supplement-data-plane') || strictRouteAb;
  if (wireGuardSmoke && (supplement || args.contains('--live-data-plane'))) {
    stderr.writeln('Run the WireGuard fixture smoke test separately.');
    exitCode = 2;
    return;
  }
  final reportPath =
      arg('report') ??
      '$repo${Platform.pathSeparator}tool${Platform.pathSeparator}'
          '${phase4Rules
              ? 'phase4_rules_report.json'
              : wireGuardSmoke
              ? 'phase2_wireguard_fixture_smoke.json'
              : dnsAbRemaining
              ? 'phase2_dns_strict_route_ab_remaining_report.json'
              : strictRouteAb
              ? 'phase2_dns_strict_route_ab_report.json'
              : supplement
              ? 'phase2_supplement_report.json'
              : args.contains('--live-data-plane')
              ? 'phase2_live_acceptance_report.json'
              : 'phase2_acceptance_report.json'}';
  final liveDataPlane = args.contains('--live-data-plane') || supplement;
  final skipTun = args.contains('--skip-tun');
  if (skipTun && liveDataPlane) {
    throw ArgumentError('--skip-tun is incompatible with live TUN tests.');
  }
  final useRealRegistry =
      !skipTun && !liveDataPlane && !args.contains('--no-real-registry');
  final rec = Recorder();
  stdout.writeln(
    'Yunxian phase-2 acceptance: core=${coreCandidate.path} peer=$peerPath',
  );
  if (!File(peerPath).existsSync()) {
    stderr.writeln('Missing controlled WireGuard peer: $peerPath');
    exitCode = 2;
    return;
  }

  final root = Directory.systemTemp.createTempSync('yunxian-acceptance-');
  final paths = AppPaths(root: root, coreDir: coreCandidate);
  final store = FileDeviceKeyStore(directory: paths.keysDir);
  final servers = JsonServerRepository(paths.serversFile);
  final started = DateTime.now();
  CoreManifest? manifest;
  var isAdmin = false;
  HttpServer? directOrigin;
  HttpServer? exitOrigin;
  Process? peer;
  var savedProfile = false;

  Future<void> runChecks() async {
    isAdmin = await isWindowsAdministrator();
    if (liveDataPlane) {
      if (args.contains('--no-real-registry')) {
        throw ArgumentError(
          '--live-data-plane requires the system proxy of the disposable lab profile.',
        );
      }
      await verifyLiveLabNetwork(supplement: supplement);
    }
    final locator = CoreLocator(paths);
    manifest = locator.loadManifest();
    final verification = await locator.verify();
    rec.check(
      'core-manifest',
      'pinned kernel and region data verified',
      verification.ok && manifest?.version == 'v1.19.35',
      '${verification.detail} sha256=${manifest?.binarySha256.substring(0, 12)} license=${manifest?.license}',
    );
    if (!verification.ok) {
      throw StateError('core verification failed: ${verification.detail}');
    }
    await locator.prepareHome();

    var healthRequests = 0;
    Future<HttpServer> startOrigin(String marker) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.uri.path.startsWith('/lab/')) {
          await lab.serveLabRequest(request, marker);
          return;
        }
        if (request.uri.path == '/health') {
          if (marker == 'EXIT') healthRequests++;
          request.response.statusCode = 204;
          await request.response.close();
          return;
        }
        request.response.headers.contentType = ContentType.text;
        request.response.write(
          '$marker|${request.uri.path}|${request.headers.host ?? ''}',
        );
        await request.response.close();
      });
      return server;
    }

    final localDirect = await startOrigin('DIRECT');
    directOrigin = localDirect;
    exitOrigin = await startOrigin('EXIT');
    final directPort = localDirect.port;

    final rng = Random.secure();
    final x25519 = X25519();
    final serverSeed = Uint8List.fromList(
      List<int>.generate(32, (_) => rng.nextInt(256)),
    );
    final serverPair = await x25519.newKeyPairFromSeed(serverSeed);
    final serverPub = await serverPair.extractPublicKey();
    final serverPriv = await serverPair.extractPrivateKeyBytes();
    final clientKey = await store.create('acceptance');
    final clientRaw = await store.resolve(clientKey.keyRef);
    final clientPrivB64 = base64.encode(clientRaw);

    Future<({Process process, int port, String Function() evidence})> startPeer(
      int requestedPort, {
      required bool isolated,
    }) async {
      final originPort = exitOrigin!.port;
      final process = await Process.start(peerPath, [
        '-private-key',
        base64.encode(serverPriv),
        '-peer-public-key',
        clientKey.publicKey,
        '-listen-port',
        '$requestedPort',
        '-target',
        '127.0.0.1:$originPort',
        '-local-ip',
        [
          exitV4,
          exitV6,
          if (liveDataPlane) lab.labChina,
          if (isolated) isolatedExitHealth,
        ].join(','),
        '-tunnel-ip',
        '172.16.0.1,fd00::1',
        '-peer-allowed-ip',
        '172.16.0.2/32,fd00::2/128',
        '-port',
        '8080',
        if (supplement) ...['-udp-echo-port', '$labUdpPort'],
      ]);
      final ready = Completer<int>();
      String? lastError;
      int? exitStatus;
      var handshakes = 0;
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line == 'WIREGUARD_HANDSHAKE_RECEIVED') handshakes++;
            final match = RegExp(
              r'^WIREGUARD_PEER_READY listen=0\.0\.0\.0:(\d+) ',
            ).firstMatch(line);
            if (match != null && !ready.isCompleted) {
              ready.complete(int.parse(match[1]!));
            }
          });
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) => lastError = line);
      unawaited(
        process.exitCode.then((code) {
          exitStatus = code;
          if (!ready.isCompleted) {
            ready.completeError(
              StateError(
                'WireGuard peer exited $code: ${lastError ?? "(no stderr)"}',
              ),
            );
          }
        }),
      );
      final int port;
      try {
        port = await ready.future.timeout(const Duration(seconds: 10));
        if (port < 1 || port > 65535) {
          throw StateError('Invalid WireGuard listener port $port');
        }
      } catch (_) {
        process.kill();
        await process.exitCode;
        rethrow;
      }
      final before = healthRequests;
      return (
        process: process,
        port: port,
        evidence: () =>
            'peer-pid=${process.pid}; endpoint=127.0.0.1:$port; '
            'handshakes=$handshakes; health-requests=${healthRequests - before}; '
            'peer-exit=${exitStatus ?? "running"}'
            '${lastError == null ? "" : "; peer-stderr=$lastError"}',
      );
    }

    ServerProfile profileFor(int port, String healthAddress) => ServerProfile(
      id: 'lab-wg',
      label: 'Controlled WireGuard exit',
      endpoint: '127.0.0.1:$port',
      publicKey: base64.encode(serverPub.bytes),
      deviceId: 'acceptance-device',
      keyRef: clientKey.keyRef,
      addresses: const ['172.16.0.2/32', 'fd00::2/128'],
      allowedRoutes: const ['0.0.0.0/0', '::/0'],
      dns: const ['1.1.1.1'],
      healthCheckUrl: 'http://$healthAddress:8080/health',
    );

    Future<void> withIsolatedPeer(
      Future<void> Function(
        String Function() evidence,
        bool Function() reachedHealth,
      )
      run,
    ) async {
      // Each Mihomo process starts with fresh WireGuard state. Match that
      // lifecycle on the remote side, including the listener and TCP state.
      final fixture = await startPeer(0, isolated: true);
      final before = healthRequests;
      try {
        await servers.save(profileFor(fixture.port, isolatedExitHealth));
        savedProfile = true;
        await run(fixture.evidence, () => healthRequests > before);
      } finally {
        fixture.process.kill();
        await fixture.process.exitCode.timeout(const Duration(seconds: 5));
      }
    }

    if (phase4Rules) {
      await withIsolatedPeer((evidence, reachedHealth) async {
        const conflictHost = 'conflict-phase4.test';
        const directHost = 'direct-phase4.test';
        final rules = JsonRuleRepository(paths.rulesFile);
        final adapter = SystemProxyAdapter(_memoryRegistry());
        final engine = WindowsNetworkEngine(
          paths: paths,
          rules: rules,
          proxy: adapter,
          hosts: {conflictHost: exitV4, directHost: '127.0.0.1'},
          tickInterval: const Duration(milliseconds: 150),
        );
        var set = upsertRule(
          const PolicyRuleSet(),
          kind: RuleKind.application,
          target: 'curl.exe',
          action: RuleAction.server,
        );
        final appId = set.rules.single.id;
        for (final host in [conflictHost, directHost]) {
          set = upsertRule(
            set,
            kind: RuleKind.domain,
            target: host,
            action: RuleAction.direct,
            match: DomainMatch.exact,
          );
        }
        Future<void> activate(int revision) async {
          await rules.save(set);
          await engine.activate(
            SessionPlan(
              sessionId: 1,
              revision: revision,
              rulesVersion: set.version,
              mode: RouteMode.rule,
              tun: false,
              proxy: true,
              lan: false,
            ),
          );
        }

        Future<void> probe(
          String id,
          String host,
          int port,
          String rule,
          String outbound,
          String marker,
        ) async {
          final mixedPort = (await engine.journal.load())!.mixedPort!;
          final pending = engine.events
              .where(
                (event) =>
                    event is EngineTrafficEvent &&
                    event.connections.any(
                      (connection) => connection.host == host,
                    ),
              )
              .cast<EngineTrafficEvent>()
              .first
              .timeout(const Duration(seconds: 8));
          final request = Process.run('curl.exe', [
            '--silent',
            '--show-error',
            '--fail',
            '--max-time',
            '9',
            '--proxy',
            'http://127.0.0.1:$mixedPort',
            '--noproxy',
            'unused.invalid',
            'http://$host:$port/lab/$id',
          ]);
          try {
            final sample = await pending;
            final connection = sample.connections.firstWhere(
              (item) => item.host == host,
            );
            final result = await request;
            final ruleMatches =
                connection.rule.toLowerCase() == rule.toLowerCase();
            rec.check(
              id,
              'request route, kernel rule and application attribution',
              result.exitCode == 0 &&
                  '${result.stdout}'.startsWith('$marker|/lab/$id|') &&
                  ruleMatches &&
                  connection.outbound == outbound &&
                  connection.app == 'curl.exe',
              'rule=${connection.reasonLabel}; outbound=${connection.outbound}; '
                  'app=${connection.app}; curl_exit=${result.exitCode}',
            );
          } catch (error) {
            final result = await request;
            rec.check(
              id,
              'kernel connection sample',
              false,
              '$error; curl_exit=${result.exitCode}; ${result.stderr}',
            );
          }
        }

        try {
          await activate(1);
          rec.check(
            'T12.health',
            'controlled WireGuard health check',
            reachedHealth(),
            evidence(),
          );
          await probe(
            'T12.application-priority',
            conflictHost,
            8080,
            'ProcessName',
            'YUNXIAN-EXIT',
            'EXIT',
          );
          set = setRuleEnabled(set, appId, false);
          await activate(2);
          await probe(
            'T12.domain-after-edit',
            directHost,
            directPort,
            'Domain',
            'DIRECT',
            'DIRECT',
          );
        } finally {
          final recovery = await engine.stop(1);
          rec.check(
            'T12.cleanup',
            'kernel and isolated proxy settings restored',
            recovery?.hasPending == false && !await paths.journalFile.exists(),
          );
        }
      });
      return;
    }

    if (strictRouteAb) {
      await runSupplementDataPlane(
        paths,
        rec.check,
        compareStrictRoute: true,
        modes: dnsAbRemaining
            ? const [RouteMode.rule, RouteMode.global]
            : RouteMode.values,
        withIsolatedPeer: withIsolatedPeer,
      );
      return;
    }
    if (wireGuardSmoke) {
      for (var i = 1; i <= 8; i++) {
        await withIsolatedPeer((evidence, reachedHealth) async {
          final engine = WindowsNetworkEngine(
            paths: paths,
            proxy: SystemProxyAdapter(_memoryRegistry()),
          );
          try {
            await engine.activate(
              SessionPlan(
                sessionId: i,
                revision: 1,
                mode: i <= 4 ? RouteMode.rule : RouteMode.global,
                tun: false,
                proxy: true,
                lan: true,
              ),
            );
            rec.check(
              'wg-smoke.$i',
              'Fresh peer verified by Mihomo and reached the lab health origin',
              reachedHealth(),
              evidence(),
            );
          } on EngineFailure catch (error) {
            rec.check(
              'wg-smoke.$i',
              'WireGuard exit verification',
              false,
              '$error; cause=${error.cause}; ${evidence()}',
            );
          } finally {
            final recovery = await engine.stop(i);
            if (recovery?.hasPending == true ||
                await paths.journalFile.exists()) {
              throw StateError(
                'Pending recovery after WireGuard fixture smoke test',
              );
            }
          }
        });
      }
      return;
    }

    final udpProbe = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final requestedPort = udpProbe.port;
    udpProbe.close();
    final fixture = await startPeer(requestedPort, isolated: false);
    peer = fixture.process;
    rec.check(
      'wg-peer',
      'controlled WireGuard exit started',
      true,
      fixture.evidence(),
    );
    final profile = profileFor(fixture.port, exitV4);
    await servers.save(profile);
    savedProfile = true;

    // Config matrix: three intake combinations x three modes.
    var matrixOk = true;
    final matrixErrors = <String>[];
    for (final (intake, tun, proxy) in [
      ('proxy-only', false, true),
      ('tun-only', true, false),
      ('dual', true, true),
    ]) {
      for (final mode in RouteMode.values) {
        final plan = SessionPlan(
          sessionId: 900,
          revision: 1,
          mode: mode,
          tun: tun,
          proxy: proxy,
          lan: true,
        );
        try {
          final config = buildMihomoConfig(
            plan: plan,
            server: mode == RouteMode.direct ? null : profile,
            privateKeyBase64: mode == RouteMode.direct ? null : clientPrivB64,
            mixedPort: 17891,
            controllerPort: 17892,
            controllerSecret: 'matrix-check-only',
          );
          final file = File(
            '${root.path}${Platform.pathSeparator}matrix-$intake-${mode.name}.yaml',
          );
          file.writeAsStringSync(config);
          final r = await Process.run(
            locator.binary.path,
            ['-d', paths.homeDir.path, '-f', file.path, '-t'],
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          ).timeout(const Duration(seconds: 15));
          if (r.exitCode != 0 ||
              !'${r.stdout}'.contains('test is successful')) {
            matrixOk = false;
            matrixErrors.add('$intake/${mode.name}: exit ${r.exitCode}');
          }
          file.deleteSync();
        } catch (error) {
          matrixOk = false;
          matrixErrors.add('$intake/${mode.name}: $error');
        }
      }
    }
    rec.check(
      'T07.config-matrix',
      '9 intake x mode configs accepted by real kernel -t',
      matrixOk,
      matrixOk ? '9/9' : matrixErrors.join('; '),
    );
    rec.check(
      'F02.no-intake',
      'plan without intakes is not startable',
      !const SessionPlan(
        sessionId: 1,
        revision: 1,
        mode: RouteMode.rule,
        tun: false,
        proxy: false,
        lan: true,
      ).hasIntake,
      'controller disables the button; engine rejects the plan',
    );

    Future<(int, String)> viaProxy(int mixedPort, String url) async {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4)
        ..findProxy = ((_) => 'PROXY 127.0.0.1:$mixedPort');
      try {
        final request = await client
            .getUrl(Uri.parse(url))
            .timeout(const Duration(seconds: 6));
        final response = await request.close().timeout(
          const Duration(seconds: 8),
        );
        final body = await utf8.decoder
            .bind(response)
            .join()
            .timeout(const Duration(seconds: 3));
        return (response.statusCode, body);
      } finally {
        client.close(force: true);
      }
    }

    Future<Map<int, String>> listeningFor(int pid) async {
      final out = await Process.run('netstat', ['-ano', '-p', 'TCP']);
      final ports = <int, String>{};
      for (final line in '${out.stdout}'.split('\n')) {
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length < 5 || parts.first != 'TCP') continue;
        if (!parts[3].toUpperCase().contains('LISTEN') || parts[4] != '$pid') {
          continue;
        }
        final local = parts[1];
        final idx = local.lastIndexOf(':');
        final port = int.tryParse(local.substring(idx + 1));
        if (port != null) ports[port] = local.substring(0, idx);
      }
      return ports;
    }

    var sessionCounter = 100;

    Future<void> scenario({
      required String id,
      required RouteMode mode,
      required Map<String, String> hosts,
      required List<(String, String, String)> requests,
      required bool realRegistry,
      bool lan = true,
    }) async {
      final sessionId = ++sessionCounter;
      RegistryStore registry;
      WindowsRegistryStore? realStore;
      ProxyObservation? snapshot;
      if (realRegistry) {
        final storeReal = WindowsRegistryStore();
        snapshot = SystemProxyAdapter(storeReal).observe();
        if (snapshot.hasEnabledProxy || snapshot.hasAutoConfig) {
          rec.check(
            '$id.real-registry',
            '$id real HKCU proxy write skipped (pre-existing proxy)',
            true,
            'using isolated registry instead',
          );
          realStore = null;
          registry = _memoryRegistry();
        } else {
          realStore = storeReal;
          registry = storeReal;
        }
      } else {
        registry = _memoryRegistry();
      }
      final adapter = SystemProxyAdapter(registry);
      late ControlClient control;
      final engine = WindowsNetworkEngine(
        paths: paths,
        proxy: adapter,
        hosts: hosts,
        clientFactory: (port, secret) =>
            control = ControlClient(port: port, secret: secret),
        tickInterval: const Duration(milliseconds: 150),
        startupTimeout: const Duration(seconds: 15),
      );
      final events = <EngineEvent>[];
      final sub = engine.events.listen(events.add);
      var completed = false;
      try {
        await engine.activate(
          SessionPlan(
            sessionId: sessionId,
            revision: 1,
            mode: mode,
            tun: false,
            proxy: true,
            lan: lan,
          ),
        );
        final active = await RecoveryJournal(paths.journalFile).load();
        final mixedPort = active!.mixedPort!;
        final pid = active.core!.pid;
        final enable = registry.read(internetSettingsKey, 'ProxyEnable');
        final server = registry.read(internetSettingsKey, 'ProxyServer')?.value;
        rec.check(
          '$id.registry',
          '$id system proxy points at verified mixed port',
          enable == const RegistryValue.dword(1) &&
              server == '127.0.0.1:$mixedPort',
          'enable=$enable server=$server',
        );

        final ports = await listeningFor(pid);
        final onlyLoopback = ports.values.every((a) => a == '127.0.0.1');
        final others = ports.keys.where((p) => p != mixedPort).toList();
        var unauth = 0;
        if (others.isNotEmpty) {
          final c = HttpClient()
            ..connectionTimeout = const Duration(seconds: 2);
          try {
            final req = await c.getUrl(
              Uri.parse('http://127.0.0.1:${others.first}/version'),
            );
            final res = await req.close();
            unauth = res.statusCode;
            await res.drain<void>();
          } finally {
            c.close(force: true);
          }
        }
        rec.check(
          '$id.loopback',
          '$id listeners are loopback-only and controller rejects anonymous request',
          onlyLoopback && others.isNotEmpty && unauth == 401,
          'ports=$ports controllerStatus=$unauth',
        );

        final ps = await Process.run('powershell.exe', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          '(Get-CimInstance Win32_Process -Filter "ProcessId=$pid").CommandLine',
        ], stdoutEncoding: utf8).timeout(const Duration(seconds: 10));
        final commandLine = '${ps.stdout}'.trim();
        rec.check(
          '$id.args',
          '$id kernel command line contains no private key or controller secret',
          commandLine.isNotEmpty &&
              !commandLine.contains(clientPrivB64) &&
              !commandLine.contains('private-key'),
          commandLine.replaceAll(root.path, '<appdata>'),
        );

        var requestsOk = true;
        final details = <String>[];
        for (final (url, marker, label) in requests) {
          try {
            final (status, body) = await viaProxy(mixedPort, url);
            final ok = status == 200 && body.startsWith('$marker|');
            if (!ok) requestsOk = false;
            details.add(
              '$label=${ok ? body.split('|').first : 'HTTP $status ${body.length > 50 ? body.substring(0, 50) : body}'}',
            );
          } catch (error) {
            requestsOk = false;
            details.add('$label=ERR $error');
          }
        }
        final diag = requestsOk
            ? details.join(', ')
            : '${details.join(', ')} || ${engine.diagnosticsLog.skip(max(0, engine.diagnosticsLog.length - 6)).join(' / ')}';
        rec.check(
          '$id.t08',
          '$id ${mode.label} controlled exit matrix',
          requestsOk,
          diag,
        );
        if (id == 'global') {
          final evidence = await smokeLabProbe(control, mixedPort);
          rec.check(
            'T07.probe-smoke',
            'Lab origin, connection match and byte accounting work with the real HTTP proxy',
            true,
            evidence,
          );
        }

        await Future<void>.delayed(const Duration(milliseconds: 450));
        final ready = events
            .whereType<EngineReadyEvent>()
            .where((e) => e.sessionId == sessionId)
            .toList();
        final traffic = events
            .whereType<EngineTrafficEvent>()
            .where((e) => e.sessionId == sessionId)
            .toList();
        final readyOk =
            ready.isNotEmpty &&
            ready.last.mode == mode &&
            ready.last.effectiveProxy &&
            !ready.last.effectiveTun &&
            (mode == RouteMode.direct
                ? ready.last.latencyMs == null
                : (ready.last.latencyMs ?? -1) >= 0);
        rec.check(
          '$id.ready',
          '$id ready event reports effective intake and exit latency',
          readyOk,
          ready.isEmpty
              ? 'none'
              : 'mode=${ready.last.mode} latency=${ready.last.latencyMs} proxy=${ready.last.effectiveProxy}',
        );
        final last = traffic.isEmpty ? null : traffic.last.traffic;
        rec.check(
          '$id.traffic',
          '$id real kernel counters observed',
          last != null && last.rxTotal + last.txTotal > 0,
          last == null ? 'none' : 'rx=${last.rxTotal} tx=${last.txTotal}',
        );

        final runtimeLeft = paths.runtimeDir.existsSync()
            ? paths.runtimeDir.listSync()
            : const [];
        final logText = engine.diagnosticsLog.join('\n');
        final journalText = await paths.journalFile.exists()
            ? await paths.journalFile.readAsString()
            : '';
        final clean =
            runtimeLeft.isEmpty &&
            !logText.contains(clientPrivB64) &&
            !journalText.contains(clientPrivB64) &&
            logText.isNotEmpty;
        rec.check(
          '$id.t10',
          '$id runtime secret config removed; logs/journal/argv contain no plaintext key',
          clean,
          'runtimeFiles=${runtimeLeft.length} logLines=${engine.diagnosticsLog.length}',
        );
        completed = true;
      } catch (error, stack) {
        rec.check(
          '$id.error',
          '$id scenario threw',
          false,
          '$error ${stack.toString().split('\n').take(2).join(' ')}',
        );
      } finally {
        await sub.cancel();
        final report = await engine.stop(sessionCounter);
        if (realStore != null && snapshot != null) {
          final after = adapter.observe();
          final restored =
              completed &&
              after.enable == snapshot.enable &&
              after.server == snapshot.server &&
              after.override == snapshot.override &&
              after.autoConfigUrl == snapshot.autoConfigUrl;
          rec.check(
            '$id.real-registry',
            '$id real HKCU proxy values restored item by item',
            restored,
            'restored=$restored enable=${after.enable?.value}',
          );
          if (!restored) {
            for (final e in {
              'ProxyEnable': snapshot.enable,
              'ProxyServer': snapshot.server,
              'ProxyOverride': snapshot.override,
              'AutoConfigUrl': snapshot.autoConfigUrl,
            }.entries) {
              if (e.value == null) {
                realStore.delete(internetSettingsKey, e.key);
              } else {
                realStore.write(internetSettingsKey, e.key, e.value!);
              }
            }
            realStore.notifyProxyChanged();
          }
        } else {
          final ok =
              report?.hasPending == false &&
              registry.read(internetSettingsKey, 'ProxyEnable') ==
                  const RegistryValue.dword(0) &&
              registry.read(internetSettingsKey, 'ProxyServer') ==
                  const RegistryValue.string(oldServer) &&
              registry.read(internetSettingsKey, 'ProxyOverride') == null &&
              await RecoveryJournal(paths.journalFile).load() == null;
          rec.check(
            '$id.restore',
            '$id owned registry items restored and recovery journal cleared',
            ok,
            'pending=${report?.hasPending}',
          );
        }
      }
    }

    await scenario(
      id: 'default',
      mode: RouteMode.rule,
      hosts: {
        'www.baidu.com': '127.0.0.1',
        'lan-test.lan': '127.0.0.1',
        'probe-unknown-9f3c.com': exitV4,
      },
      requests: [
        ('http://www.baidu.com:$directPort/cn-domain', 'DIRECT', 'cn-domain'),
        ('http://lan-test.lan:$directPort/lan-domain', 'DIRECT', 'lan-domain'),
        (
          'http://probe-unknown-9f3c.com:8080/unknown-domain',
          'EXIT',
          'unknown-domain',
        ),
        ('http://$exitV4:8080/ipv4-exit', 'EXIT', 'ipv4-literal'),
        ('http://[$exitV6]:8080/ipv6-exit', 'EXIT', 'ipv6-literal'),
      ],
      realRegistry: useRealRegistry,
    );
    await scenario(
      id: 'global',
      mode: RouteMode.global,
      hosts: {
        'www.baidu.com': exitV4,
        'lan-test.lan': '127.0.0.1',
        'probe-unknown-9f3c.com': exitV4,
      },
      requests: [
        ('http://www.baidu.com:8080/global-cn', 'EXIT', 'global-cn'),
        (
          'http://probe-unknown-9f3c.com:8080/global-unknown',
          'EXIT',
          'global-unknown',
        ),
        ('http://lan-test.lan:$directPort/global-lan', 'DIRECT', 'global-lan'),
      ],
      realRegistry: false,
    );
    await scenario(
      id: 'direct',
      mode: RouteMode.direct,
      hosts: {
        'www.baidu.com': '127.0.0.1',
        'probe-unknown-9f3c.com': '127.0.0.1',
      },
      requests: [
        ('http://www.baidu.com:$directPort/direct-cn', 'DIRECT', 'direct-cn'),
        (
          'http://probe-unknown-9f3c.com:$directPort/direct-unknown',
          'DIRECT',
          'direct-unknown',
        ),
      ],
      realRegistry: false,
    );
    await scenario(
      id: 'default-lan-off',
      mode: RouteMode.rule,
      lan: false,
      hosts: {'lan-test.lan': exitV4, 'www.baidu.com': '127.0.0.1'},
      requests: [
        ('http://lan-test.lan:8080/lan-off', 'EXIT', 'lan-off'),
        (
          'http://www.baidu.com:$directPort/cn-still-direct',
          'DIRECT',
          'cn-still-direct',
        ),
      ],
      realRegistry: false,
    );

    // ---- T09: real cross-process crash recovery ----------------------------
    Process? crashHelper;
    int? crashCorePid;
    final crashKey =
        'Software\\Yunxian\\Acceptance\\${DateTime.now().microsecondsSinceEpoch}';
    try {
      final crashRoot = Directory(
        '${root.path}${Platform.pathSeparator}crash-root',
      )..createSync();
      final registry = WindowsRegistryStore();
      registry.ensureKey(crashKey);
      crashHelper = await Process.start(Platform.resolvedExecutable, [
        'run',
        'tool/phase2_crash_helper.dart',
        '--root=${crashRoot.path}',
        '--core=${coreCandidate.path}',
        '--subkey=$crashKey',
      ], workingDirectory: cwd);
      final helperLog = <String>[];
      final helperReady = Completer<void>();
      crashHelper.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            helperLog.add(line);
            if (line.contains('CRASH_HELPER_READY') &&
                !helperReady.isCompleted) {
              helperReady.complete();
            }
          });
      crashHelper.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(helperLog.add);
      crashHelper.exitCode.then((code) {
        if (!helperReady.isCompleted) {
          helperReady.completeError(
            StateError('crash helper exited $code: ${helperLog.join(' | ')}'),
          );
        }
      });
      await helperReady.future.timeout(const Duration(seconds: 45));
      final crashPaths = AppPaths(root: crashRoot, coreDir: coreCandidate);
      final active = await RecoveryJournal(crashPaths.journalFile).load();
      final corePid = active!.core!.pid;
      crashCorePid = corePid;
      final recoveryEngine = WindowsNetworkEngine(
        paths: crashPaths,
        proxy: SystemProxyAdapter(registry, subKey: crashKey),
      );
      final liveRecovery = await recoveryEngine.recoverPending();
      final coreStillRunning = await const WindowsProcessInspector().belongsTo(
        corePid,
        active.core!.path.replaceAll('\\', '/'),
      );
      rec.check(
        'T09.live-session',
        'a second process leaves the live session, proxy, and journal intact',
        !liveRecovery.hadJournal &&
            coreStillRunning &&
            registry.read(crashKey, 'ProxyEnable') ==
                const RegistryValue.dword(1) &&
            (await RecoveryJournal(crashPaths.journalFile).load())?.core?.pid ==
                corePid,
        'coreStillRunning=$coreStillRunning',
      );
      crashHelper.kill();
      await crashHelper.exitCode.timeout(const Duration(seconds: 8));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final leftEnabled =
          registry.read(crashKey, 'ProxyEnable') ==
          const RegistryValue.dword(1);
      final journalStillThere =
          await RecoveryJournal(crashPaths.journalFile).load() != null;
      try {
        final report = await recoveryEngine.recoverPending();
        final restored =
            registry.read(crashKey, 'ProxyEnable') ==
                const RegistryValue.dword(0) &&
            registry.read(crashKey, 'ProxyServer') ==
                const RegistryValue.string(oldServer) &&
            registry.read(crashKey, 'ProxyOverride') == null;
        final journalGone =
            await RecoveryJournal(crashPaths.journalFile).load() == null;
        final runtimeLeft = crashPaths.runtimeDir.existsSync()
            ? crashPaths.runtimeDir.listSync()
            : const [];
        final coreStillAlive = await const WindowsProcessInspector().belongsTo(
          corePid,
          '${coreCandidate.path}${Platform.pathSeparator}mihomo.exe',
        );
        rec.check(
          'T09.crash-recovery',
          'hard-killed app process: new process terminates orphan kernel and restores owned registry items',
          leftEnabled &&
              journalStillThere &&
              report.hadJournal &&
              report.coreStopped &&
              !report.hasPending &&
              restored &&
              journalGone &&
              runtimeLeft.isEmpty &&
              !coreStillAlive,
          'leftEnabled=$leftEnabled journal=$journalStillThere coreStopped=${report.coreStopped} restored=$restored journalGone=$journalGone orphanAlive=$coreStillAlive',
        );
      } finally {
        await recoveryEngine.stop(42);
      }
    } catch (error, stack) {
      rec.check(
        'T09.crash-recovery',
        'hard-killed app process crash recovery',
        false,
        '$error',
      );
      stderr.writeln(stack);
    } finally {
      try {
        crashHelper?.kill();
      } catch (_) {}
      if (crashCorePid != null) {
        try {
          await const WindowsProcessInspector().terminate(
            crashCorePid,
            '${coreCandidate.path}${Platform.pathSeparator}mihomo.exe',
          );
        } catch (_) {}
      }
      if (crashKey.isNotEmpty) {
        try {
          WindowsRegistryStore().deleteTree(crashKey);
        } catch (_) {}
      }
    }

    rec.check(
      'environment.privilege',
      'acceptance process privilege',
      true,
      skipTun
          ? 'TUN activation skipped, isolated proxy registry'
          : isAdmin
          ? 'administrator: live data plane ${liveDataPlane ? 'requested' : 'requires --live-data-plane in the isolated lab'}'
          : 'standard user: TUN permission failure classified',
    );
    if (!isAdmin && !skipTun) {
      final mem = _memoryRegistry();
      final engine = WindowsNetworkEngine(
        paths: paths,
        proxy: SystemProxyAdapter(mem),
        hosts: const {},
      );
      try {
        await engine.activate(
          const SessionPlan(
            sessionId: 501,
            revision: 1,
            mode: RouteMode.direct,
            tun: true,
            proxy: false,
            lan: true,
          ),
        );
        rec.check(
          'T07.tun-only',
          'TUN activation must not report success without permission',
          false,
          'activate succeeded',
        );
      } on EngineFailure catch (failure) {
        final runtimeLeft = paths.runtimeDir.existsSync()
            ? paths.runtimeDir.listSync()
            : const [];
        final journalGone =
            await RecoveryJournal(paths.journalFile).load() == null;
        rec.check(
          'T07.tun-only',
          'TUN-only returns permissionDenied at apply_tun, retryable=false',
          failure.code == FailureCode.permissionDenied &&
              failure.step == FailureStep.applyTun &&
              !failure.retryable,
          'code=${failure.code.id} step=${failure.step.id}',
        );
        rec.check(
          'T09.tun-cleanup',
          'TUN failure leaves no process, config or journal',
          runtimeLeft.isEmpty &&
              journalGone &&
              mem.read(internetSettingsKey, 'ProxyEnable') ==
                  const RegistryValue.dword(0),
          'runtimeFiles=${runtimeLeft.length} journalCleared=$journalGone',
        );
      } finally {
        await engine.stop(501);
      }

      // Use a fresh peer to isolate TUN permission from earlier WireGuard sessions.
      await withIsolatedPeer((evidence, reachedHealth) async {
        final dualRegistry = _memoryRegistry();
        final dual = WindowsNetworkEngine(
          paths: paths,
          proxy: SystemProxyAdapter(dualRegistry),
          hosts: {'probe-unknown-9f3c.com': exitV4},
          tickInterval: const Duration(milliseconds: 200),
        );
        try {
          await dual.activate(
            const SessionPlan(
              sessionId: 502,
              revision: 1,
              mode: RouteMode.rule,
              tun: true,
              proxy: true,
              lan: true,
            ),
          );
          rec.check(
            'T07.dual',
            'dual intake TUN failure must not report success',
            false,
            'activate succeeded',
          );
        } on EngineFailure catch (failure) {
          final runtimeLeft = paths.runtimeDir.existsSync()
              ? paths.runtimeDir.listSync()
              : const [];
          final journalGone =
              await RecoveryJournal(paths.journalFile).load() == null;
          final clean =
              reachedHealth() &&
              failure.code == FailureCode.permissionDenied &&
              failure.recovery?.hasPending == false &&
              dualRegistry.read(internetSettingsKey, 'ProxyEnable') ==
                  const RegistryValue.dword(0) &&
              dualRegistry.read(internetSettingsKey, 'ProxyServer') ==
                  const RegistryValue.string(oldServer) &&
              dualRegistry.read(internetSettingsKey, 'ProxyOverride') == null &&
              runtimeLeft.isEmpty &&
              journalGone;
          rec.check(
            'T07.dual',
            'dual intake TUN failure reports cause and restores owned settings',
            clean,
            'code=${failure.code.id} recovery=${failure.recovery?.summary}; ${evidence()}',
          );
        } finally {
          await dual.stop(502);
        }
      });
    }

    if (supplement) {
      await runSupplementDataPlane(paths, rec.check);
    } else if (liveDataPlane) {
      await runLiveDataPlane(paths, rec.check);
    }

    {
      try {
        for (final result in await runGeoMissing(coreCandidate, root)) {
          rec.check(
            result['id'] as String,
            'pinned kernel and missing-region classification',
            result['passed'] == true,
            jsonEncode(result),
          );
        }
      } catch (error) {
        rec.check(
          'T08.geo-missing',
          'missing region data check',
          false,
          '$error',
        );
      }
    }

    final leaks = <String>[];
    for (final file in root.listSync(recursive: true).whereType<File>()) {
      try {
        final bytes = file.readAsBytesSync();
        final text = latin1.decode(bytes, allowInvalid: true);
        if (text.contains(clientPrivB64)) {
          leaks.add(
            'base64 in ${file.path.replaceAll(root.path, '<appdata>')}',
          );
        }
        for (var i = 0; i + clientRaw.length <= bytes.length; i++) {
          var same = true;
          for (var j = 0; j < clientRaw.length; j++) {
            if (bytes[i + j] != clientRaw[j]) {
              same = false;
              break;
            }
          }
          if (same) {
            leaks.add(
              'raw key in ${file.path.replaceAll(root.path, '<appdata>')}',
            );
            break;
          }
        }
      } catch (_) {}
    }
    rec.check(
      'T10.file-scan',
      'no plaintext private key in any app-data file',
      leaks.isEmpty,
      leaks.isEmpty ? 'app-data scan complete' : leaks.join('; '),
    );
    final keyFile = File(
      '${paths.keysDir.path}${Platform.pathSeparator}${clientKey.keyRef}.key',
    );
    rec.check(
      'T10.dpapi',
      'device key stored as DPAPI ciphertext',
      keyFile.existsSync() &&
          keyFile.readAsBytesSync().sublist(0, 4).join(',') == '89,88,75,49',
      'YXK1 + DPAPI',
    );
  }

  try {
    await runChecks();
  } catch (error, stack) {
    rec.check('harness', 'acceptance harness failed', false, '$error');
    stderr.writeln(stack);
  } finally {
    if (savedProfile) {
      try {
        await servers.remove('lab-wg');
      } catch (_) {}
    }
    try {
      peer?.kill();
    } catch (_) {}
    try {
      await directOrigin?.close(force: true);
    } catch (_) {}
    try {
      await exitOrigin?.close(force: true);
    } catch (_) {}
    try {
      if (await paths.journalFile.exists()) {
        stderr.writeln('Preserved pending recovery in ${root.path}');
      } else if (await root.exists()) {
        await root.delete(recursive: true);
      }
    } catch (_) {}
  }

  int passingCases(String prefix) => rec.entries
      .where(
        (entry) =>
            (entry['id'] as String).startsWith(prefix) &&
            entry['passed'] == true,
      )
      .length;
  final dnsComparison = {
    'offReproduced': passingCases('dns-ab.off.'),
    'onPassed': passingCases('dns-ab.on.'),
    'restored': passingCases('dns-ab.restore.'),
  };
  final expectedPairs = dnsAbRemaining ? 4 : 6;
  final dnsComparisonComplete =
      dnsComparison['offReproduced'] == expectedPairs &&
      dnsComparison['onPassed'] == expectedPairs &&
      dnsComparison['restored'] == 2 * expectedPairs;
  final report = {
    'schema': 1,
    'phase': 2,
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'durationSeconds': DateTime.now().difference(started).inSeconds,
    'environment': {
      'os': Platform.operatingSystemVersion,
      'dart': Platform.version,
      'core': manifest?.version,
      'coreSha256': manifest?.binarySha256,
      'geoSnapshot': manifest?.snapshotDate,
      'admin': isAdmin,
      'liveDataPlane': liveDataPlane,
      if (supplement) 'supplementDataPlane': true,
      if (strictRouteAb) 'strictRouteAb': true,
      if (strictRouteAb)
        'strictRouteAbScope': dnsAbRemaining ? 'rule-global' : 'full',
      if (strictRouteAb || wireGuardSmoke) 'isolatedWireGuardPeer': true,
    },
    'passed': rec.passed,
    'failed': rec.failed,
    if (strictRouteAb)
      'dnsStrictRouteComparison': {
        ...dnsComparison,
        'expectedPairs': expectedPairs,
        'complete': dnsComparisonComplete && rec.failed == 0,
      },
    'skipped': [
      if (!liveDataPlane || supplement)
        'T07 live TUN-only/dual IPv4 TCP matrix and continuity',
      if (!liveDataPlane || supplement) 'T08 GeoIP(CN) isolated IP literal',
      if (isAdmin || skipTun) 'T07 standard-user TUN denial',
      if (strictRouteAb)
        'T08 missing region data negative case (separate from DNS A/B)',
      if (dnsAbRemaining) 'DNS A/B direct-mode pairs (covered by prior report)',
      if (strictRouteAb || wireGuardSmoke)
        'Ordinary acceptance checks (separate from this focused run)',
    ],
    'checks': rec.entries,
  };
  final reportFile = File(reportPath);
  await reportFile.parent.create(recursive: true);
  await reportFile.writeAsString(
    const JsonEncoder.withIndent('  ').convert(report),
  );
  if (strictRouteAb) {
    stdout.writeln(
      'DNS A/B off_reproduced=${dnsComparison['offReproduced']}/$expectedPairs '
      'on_passed=${dnsComparison['onPassed']}/$expectedPairs '
      'restored=${dnsComparison['restored']}/${2 * expectedPairs}',
    );
  }
  stdout.writeln(
    'RESULT passed=${rec.passed} failed=${rec.failed} report=${reportFile.path}',
  );
  if (rec.failed > 0 || (strictRouteAb && !dnsComparisonComplete)) exitCode = 1;
}

RegistryStore _memoryRegistry() => MemRegistry()
  ..seed(internetSettingsKey, {
    'ProxyEnable': const RegistryValue.dword(0),
    'ProxyServer': const RegistryValue.string(oldServer),
  });
