import '../domain/engine.dart';
import 'engine.dart';
import 'server_ports.dart';

/// Probe the active route (including its local inputs) and the other members
/// in the same kernel. Never start a second WireGuard client for these peers.
Future<({EngineFailure? failure, List<ServerProbeResult> results})>
probeOnlineServers({
  required NetworkEngine engine,
  required String activeId,
  required List<String> alternatives,
  required bool Function() isCurrent,
}) async {
  final results = <ServerProbeResult>[];
  var finished = false;
  EngineFailure? failure;
  Future<void> probeActive() async {
    try {
      final delay = await engine.probeExit();
      if (delay == null) {
        throw const EngineFailure(
          '无法确认当前服务器出口。',
          code: FailureCode.exitUnreachable,
          step: FailureStep.verifyExit,
          retryable: true,
        );
      }
      results.add(
        ServerProbeResult(
          serverId: activeId,
          reachable: true,
          latencyMs: delay,
        ),
      );
    } catch (error) {
      failure = error is EngineFailure
          ? error
          : const EngineFailure(
              '当前服务器出口探测失败。',
              code: FailureCode.exitUnreachable,
              step: FailureStep.verifyExit,
              retryable: true,
            );
      results.add(ServerProbeResult.unreachable(activeId, failure!.message));
    }
  }

  final queue = alternatives.iterator;
  Future<void> probeNext(OnlineServerEngine online) async {
    while (!finished && isCurrent() && queue.moveNext()) {
      final id = queue.current;
      try {
        final delay = await online.probeAlternative(
          id,
          timeout: const Duration(seconds: 6),
        );
        if (finished || !isCurrent()) return;
        results.add(
          ServerProbeResult(serverId: id, reachable: true, latencyMs: delay),
        );
      } catch (error) {
        if (finished || !isCurrent()) return;
        results.add(
          ServerProbeResult.unreachable(
            id,
            error is EngineFailure && error.code == FailureCode.configInvalid
                ? '服务器未加载，请检查配置和设备密钥'
                : '出口探测失败',
          ),
        );
      }
    }
  }

  final active = probeActive();
  final pending = Future.wait([
    if (engine case OnlineServerEngine online)
      for (var i = 0; i < alternatives.length && i < 3; i++) probeNext(online),
  ]);
  await active;
  // Lost local inputs require immediate cleanup, even if a remote server
  // never answers. A late response cannot populate a subsequent round.
  if (isCurrent() &&
      (failure == null ||
          failure!.code == FailureCode.exitTimeout ||
          failure!.code == FailureCode.exitUnreachable)) {
    await pending;
  }
  finished = true;
  return (failure: failure, results: results);
}
