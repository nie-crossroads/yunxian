// Phase-3 time-sliced probe for the real AWS Sydney WireGuard exit. Run from
// client/ with the ordinary app data directory:
//
//   dart run tool/phase3_performance.dart --label=slot1 \
//     --server-host=<host> --report=../tool/phase3_performance_report.json
//
// All proxied requests use the real engine and its system-proxy intake. No
// private key, controller secret or local public address is written to the
// report. The report stores only aggregate timings and counters.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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

String? arg(List<String> args, String name) {
  for (final a in args) {
    if (a.startsWith('--$name=')) return a.substring(name.length + 3);
  }
  return null;
}

class CurlTiming {
  CurlTiming(
    this.exitCode,
    this.status,
    this.timeSeconds,
    this.bytes,
    this.uploadBytes,
    this.speed,
  );
  final int exitCode;
  final int status;
  final double timeSeconds;
  final int bytes;
  final int uploadBytes;
  final double speed;
}

Future<CurlTiming> timedCurl(List<String> args) async {
  final r = await Process.run(
    'curl.exe',
    [
      '-sS',
      ...args,
      '-w',
      '\n__M__%{http_code} %{time_total} %{size_download} %{size_upload} %{speed_download}',
    ],
    stdoutEncoding: null,
    stderrEncoding: null,
  );
  final out = utf8.decode(r.stdout as List<int>, allowMalformed: true);
  final m = RegExp(r'__M__(\d+) ([0-9.]+) ([0-9]+) ([0-9]+) ([0-9.]+)')
      .firstMatch(out);
  return CurlTiming(
    r.exitCode,
    int.tryParse(m?.group(1) ?? '') ?? 0,
    double.tryParse(m?.group(2) ?? '') ?? 0,
    int.tryParse(m?.group(3) ?? '') ?? 0,
    int.tryParse(m?.group(4) ?? '') ?? 0,
    double.tryParse(m?.group(5) ?? '') ?? 0,
  );
}

Future<(int, int)> serverTransfer(
  String keyPath,
  String host,
  String devicePublicKey,
) async {
  final r = await Process.run('ssh.exe', [
    '-i',
    keyPath,
    '-o',
    'BatchMode=yes',
    '-o',
    'ConnectTimeout=10',
    'ubuntu@$host',
    'sudo -n wg show wg0 transfer',
  ]);
  if (r.exitCode != 0) {
    throw StateError('无法读取 WireGuard 计数，SSH 退出码 ${r.exitCode}');
  }
  for (final line in '${r.stdout}'.split(RegExp(r'\r?\n'))) {
    final fields = line.split('\t');
    if (fields.length == 3 && fields[0] == devicePublicKey) {
      return (int.parse(fields[1]), int.parse(fields[2]));
    }
  }
  throw StateError('original wg peer not found');
}

void main(List<String> args) async {
  final label = arg(args, 'label') ?? 'slot1';
  final reportPath =
      arg(args, 'report') ?? '../tool/phase3_performance_report.json';
  final serverHost = arg(args, 'server-host') ?? arg(args, 'server-ip');
  if (serverHost == null || serverHost.isEmpty) {
    stderr.writeln('--server-host is required');
    exitCode = 2;
    return;
  }
  final userProfile = Platform.environment['USERPROFILE'] ?? '';
  final keyPath = arg(args, 'ssh-key') ?? '$userProfile\\.ssh\\yunxian-aws';
  final startedAt = DateTime.now();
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
  const serverId = 'aws-sydney';
  final profile = (await engine.servers.list()).singleWhere(
    (profile) => profile.id == serverId,
  );
  final devicePublicKey = await engine.keyStore.readPublicKey(profile.keyRef);
  final work = await Directory.systemTemp.createTemp('yunxian-speed-');
  TrafficSnapshot? traffic;
  final subscription = engine.events.listen((event) {
    if (event is EngineTrafficEvent) traffic = event.traffic;
  });

  int sessionId = 700;
  try {
    final serverBefore = await serverTransfer(
      keyPath,
      serverHost,
      devicePublicKey,
    );
    final uploadFile = File('${work.path}${Platform.pathSeparator}upload.bin');
    uploadFile.writeAsBytesSync(List<int>.filled(2 * 1024 * 1024, 0));
    var activated = false;
    final sw = Stopwatch()..start();
    for (var attempt = 1; attempt <= 3 && !activated; attempt++) {
      try {
        await engine.activate(
          SessionPlan(
            sessionId: ++sessionId,
            revision: 1,
            mode: RouteMode.global,
            tun: false,
            proxy: true,
            lan: true,
            serverId: serverId,
          ),
        );
        activated = true;
      } on EngineFailure catch (failure) {
        if (attempt == 3) rethrow;
        stdout.writeln(
          'activate attempt $attempt failed: ${failure.code.name}',
        );
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    final activateMs = sw.elapsedMilliseconds;
    final port = (await engine.journal.load())?.mixedPort;
    final proxyArg = ['-x', 'http://127.0.0.1:$port'];
    stdout.writeln(
      'active mode=global proxy port=$port activateMs=$activateMs',
    );

    // Latency + HTTP-level failure rate (20 transfers, same destination).
    final latencies = <double>[];
    var failures = 0;
    for (var i = 0; i < 20; i++) {
      final t = await timedCurl([
        '--max-time',
        '20',
        ...proxyArg,
        '-o',
        'NUL',
        'https://checkip.amazonaws.com',
      ]);
      if (t.exitCode == 0 && t.status == 200) {
        latencies.add(t.timeSeconds * 1000);
      } else {
        failures++;
      }
      // Avoid being mistaken for a burst test; still fast enough for a
      // representative sample.
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    latencies.sort();
    double percentile(List<double> values, double p) {
      if (values.isEmpty) return 0;
      final index = ((values.length - 1) * p).round();
      return values[index];
    }

    final latency = {
      'attempts': 20,
      'successes': latencies.length,
      'failures': failures,
      'failureRatePct': double.parse((failures * 100 / 20).toStringAsFixed(1)),
      'minMs': latencies.isEmpty
          ? null
          : double.parse(latencies.first.toStringAsFixed(1)),
      'p50Ms': double.parse(percentile(latencies, .5).toStringAsFixed(1)),
      'p90Ms': double.parse(percentile(latencies, .9).toStringAsFixed(1)),
      'maxMs': latencies.isEmpty
          ? null
          : double.parse(latencies.last.toStringAsFixed(1)),
      'meanMs': latencies.isEmpty
          ? null
          : double.parse(
              (latencies.reduce((a, b) => a + b) / latencies.length)
                  .toStringAsFixed(1),
            ),
    };
    stdout.writeln('latency=$latency');

    // ICMP to the EC2 public address is filtered here; record that fact and use
    // the HTTP failure rate above as the observable loss proxy.
    final ping = await Process.run('ping.exe', [
      '-n',
      '10',
      '-w',
      '1500',
      serverHost,
    ]);
    final pingOut = '${ping.stdout}${ping.stderr}';
    final received = RegExp(
      r'TTL=\d+',
      caseSensitive: false,
    ).allMatches(pingOut).length;
    final icmp = {
      'attempted': 10,
      'replies': received,
      'available': received > 0,
      'note': received == 0
          ? 'ICMP echo to the EC2 public address was filtered; use the HTTP failure rate above as the loss proxy.'
          : 'ICMP echo to the EC2 public address.',
    };
    stdout.writeln('icmp=$icmp');

    // Throughput: two downloads and two uploads; report each sample.
    final downloads = <Map<String, Object?>>[];
    for (var i = 0; i < 2; i++) {
      final t = await timedCurl([
        '--max-time',
        '90',
        ...proxyArg,
        '-o',
        'NUL',
        'https://speed.cloudflare.com/__down?bytes=5000000',
      ]);
      downloads.add({
        'exit': t.exitCode,
        'http': t.status,
        'bytes': t.bytes,
        'seconds': double.parse(t.timeSeconds.toStringAsFixed(3)),
        'bytesPerSecond': t.speed.round(),
      });
    }
    final uploads = <Map<String, Object?>>[];
    for (var i = 0; i < 2; i++) {
      final t = await timedCurl([
        '--max-time',
        '90',
        ...proxyArg,
        '-X',
        'POST',
        '--data-binary',
        '@${uploadFile.path}',
        '-H',
        'Content-Type: application/octet-stream',
        '-o',
        'NUL',
        'https://speed.cloudflare.com/__up',
      ]);
      uploads.add({
        'exit': t.exitCode,
        'http': t.status,
        'bytes': t.uploadBytes,
        'seconds': double.parse(t.timeSeconds.toStringAsFixed(3)),
        'bytesPerSecond': t.timeSeconds > 0
            ? (t.uploadBytes / t.timeSeconds).round()
            : 0,
      });
    }
    stdout.writeln('download=$downloads upload=$uploads');

    await Future<void>.delayed(const Duration(milliseconds: 2000));
    // Keep listening during the delay so the one-second Mihomo traffic ticker
    // publishes the final totals before the counters are compared.
    final local = traffic;
    final serverAfter = await serverTransfer(
      keyPath,
      serverHost,
      devicePublicKey,
    );
    final serverRx = math.max(0, serverAfter.$1 - serverBefore.$1);
    final serverTx = math.max(0, serverAfter.$2 - serverBefore.$2);
    final localRx = local?.rxTotal ?? 0;
    final localTx = local?.txTotal ?? 0;
    final metering = {
      'appTraffic': {'rxTotal': localRx, 'txTotal': localTx},
      'serverPeerDelta': {'rxBytes': serverRx, 'txBytes': serverTx},
      'directionMap': 'app txTotal corresponds to server rxBytes; app rxTotal corresponds to server txBytes.',
      'deltaBytes': {
        'serverRxMinusAppTx': serverRx - localTx,
        'serverTxMinusAppRx': serverTx - localRx,
      },
      'ratioPct': {
        'serverRxOverAppTx': localTx == 0
            ? null
            : double.parse((serverRx * 100 / localTx).toStringAsFixed(1)),
        'serverTxOverAppRx': localRx == 0
            ? null
            : double.parse((serverTx * 100 / localRx).toStringAsFixed(1)),
      },
      'explanation': 'The server counter includes WireGuard/UDP/IP overhead and handshakes; the app counter is read from the Mihomo traffic ticker.',
    };
    stdout.writeln('metering=$metering');

    final stopWatch = Stopwatch()..start();
    final report = await engine.stop(sessionId);
    final stopMs = stopWatch.elapsedMilliseconds;
    final after = proxy.observe();
    final recovery = {
      'stopMs': stopMs,
      'pending': report?.hasPending,
      'coreStopped': report?.coreStopped,
      'journalRemains': paths.journalFile.existsSync(),
      'registryRestored':
          after.enable?.value == before.enable?.value &&
          after.server?.value == before.server?.value &&
          after.override?.value == before.override?.value,
    };
    stdout.writeln('recovery=$recovery');

    final file = File(reportPath);
    Map<String, dynamic> existing = {};
    if (file.existsSync()) {
      existing = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    }
    final slots = Map<String, dynamic>.from(existing['slots'] as Map? ?? {});
    slots[label] = {
      'startedAt': startedAt.toUtc().toIso8601String(),
      'completedAt': DateTime.now().toUtc().toIso8601String(),
      'mode': 'global',
      'intake': 'system proxy only (TUN not requested)',
      'serverExitIp': serverHost,
      'activateMs': activateMs,
      'latency': latency,
      'icmp': icmp,
      'download': downloads,
      'upload': uploads,
      'metering': metering,
      'recovery': recovery,
    };
    existing['generatedAt'] = DateTime.now().toUtc().toIso8601String();
    existing['platform'] = Platform.operatingSystem;
    existing['note'] =
        'All measurements use the real AWS Sydney WireGuard peer through the app engine. '
        'ICMP is filtered by AWS and is therefore unavailable.';
    existing['slots'] = slots;
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(existing),
    );
    stdout.writeln('WROTE $label -> ${file.absolute.path}');
    exitCode =
        recovery['registryRestored'] == true &&
            recovery['pending'] == false &&
            recovery['coreStopped'] == true &&
            recovery['journalRemains'] == false
        ? 0
        : 1;
  } finally {
    try {
      await engine.stop(sessionId);
    } finally {
      await subscription.cancel();
      await work.delete(recursive: true);
    }
  }
}
