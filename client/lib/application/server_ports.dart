import '../domain/server.dart';

/// Persistence port for server profiles used by the coordinator.
abstract interface class ServerCatalog {
  Future<List<ServerProfile>> list();
  Future<void> select(String id);
}

const int defaultSpeedTestMaxBytes = 5 * 1024 * 1024;
const Duration defaultSpeedTestMaxDuration = Duration(seconds: 5);
const String defaultSpeedTestUrl =
    'https://speed.cloudflare.com/__down?bytes=$defaultSpeedTestMaxBytes';

class ServerProbeResult {
  const ServerProbeResult({
    required this.serverId,
    required this.reachable,
    this.latencyMs,
    this.detail,
  });

  final String serverId;
  final bool reachable;
  final int? latencyMs;
  final String? detail;

  factory ServerProbeResult.unreachable(String serverId, String detail) =>
      ServerProbeResult(serverId: serverId, reachable: false, detail: detail);
}

class SpeedTestResult {
  const SpeedTestResult({
    required this.serverId,
    required this.ok,
    this.bytes = 0,
    this.duration = Duration.zero,
    this.detail,
  });

  final String serverId;
  final bool ok;
  final int bytes;
  final Duration duration;
  final String? detail;

  double get bytesPerSecond {
    final micros = duration.inMicroseconds;
    if (micros <= 0) return 0;
    return bytes * 1000000 / micros;
  }

  double get megabitsPerSecond => bytesPerSecond * 8 / 1000000;

  factory SpeedTestResult.failure(String serverId, String detail) =>
      SpeedTestResult(serverId: serverId, ok: false, detail: detail);
}

/// Measures server availability, exit latency and optional limited throughput.
abstract interface class ServerProber {
  /// Stop the temporary kernel and wait for its configuration to be removed.
  Future<void> shutdown();

  Future<List<ServerProbeResult>> probeLatency(
    List<ServerProfile> profiles, {
    Duration timeout = const Duration(seconds: 6),
  });

  Future<SpeedTestResult> speedTest(
    ServerProfile profile, {
    int maxBytes = defaultSpeedTestMaxBytes,
    Duration maxDuration = defaultSpeedTestMaxDuration,
  });
}
