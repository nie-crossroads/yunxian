import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/session.dart';
import '../infrastructure/platform/public_ip.dart';
import '../infrastructure/storage/event_log.dart';
import 'server_coordinator.dart';
import 'session_controller.dart';

final publicIpClientProvider = Provider<PublicIpClient>(
  (ref) => PublicIpClient(),
);
final networkChecksProvider = Provider<NetworkChecks>(NetworkChecks.new);

class CheckResult {
  const CheckResult(
    this.event,
    this.outcome,
    this.detail, {
    this.address,
    this.failure,
  });
  final RuntimeEvent event;
  final Outcome outcome;
  final String detail;
  final PublicIp? address;
  final FailureCode? failure;
  bool get failed => outcome == Outcome.failed || outcome == Outcome.timeout;

  String get label => switch (event) {
    RuntimeEvent.publicIp => '外网 IP',
    RuntimeEvent.dns => '系统 DNS',
    RuntimeEvent.core => '本机内核',
    RuntimeEvent.geo => '区域数据',
    RuntimeEvent.intake => '本机入口',
    RuntimeEvent.server => '服务器出口',
    RuntimeEvent.recovery => '系统设置恢复',
    _ => '网络诊断',
  };
}

class NetworkChecks {
  NetworkChecks(this.ref);
  final Ref ref;
  bool _busy = false;

  Future<List<CheckResult>> run({required bool full}) async {
    final session = ref.read(sessionProvider);
    final controller = ref.read(sessionProvider.notifier);
    final version = controller.checkVersion;
    final engine = ref.read(networkEngineProvider);
    final client = ref.read(publicIpClientProvider);
    final log = ref.read(eventLogProvider);
    final event = full ? RuntimeEvent.diagnostics : RuntimeEvent.publicIp;
    final running = session.running;

    bool current() =>
        ref.mounted &&
        version == controller.checkVersion &&
        ref.read(sessionProvider).phase == session.phase;
    List<CheckResult> skip(String reason) {
      log.record(event, Outcome.skipped, phase: session.phase);
      return [CheckResult(event, Outcome.skipped, reason)];
    }

    if (_busy || ref.read(serverCoordinatorProvider).busy) {
      return skip('已有检测正在进行，请稍后重试。');
    }
    if (!running &&
        session.phase != SessionPhase.idle &&
        session.phase != SessionPhase.failed) {
      return skip('连接状态正在变化，请稍后重试。');
    }
    if (session.recoveryPending) return skip('请先在设置中完成系统设置恢复。');
    if (engine == null) return skip('本机网络引擎未就绪。');

    _busy = true;
    log.record(event, Outcome.started, phase: session.phase);
    final port = engine.mixedPort;
    Future<CheckResult> ip() async {
      if (running && port == null) {
        return const CheckResult(
          RuntimeEvent.publicIp,
          Outcome.failed,
          '当前入口不可用，已停止查询。',
        );
      }
      try {
        final address = await client.lookup(running ? port : null);
        return CheckResult(
          RuntimeEvent.publicIp,
          Outcome.passed,
          '${address.address} · ${address.location}',
          address: address,
        );
      } on TimeoutException {
        return const CheckResult(
          RuntimeEvent.publicIp,
          Outcome.timeout,
          '查询超时，请检查网络或稍后重试。',
        );
      } catch (_) {
        return const CheckResult(
          RuntimeEvent.publicIp,
          Outcome.failed,
          '无法获取外网 IP，请检查网络或稍后重试。',
        );
      }
    }

    Future<CheckResult> dns() async {
      try {
        if (await client.resolveDns()) {
          return const CheckResult(
            RuntimeEvent.dns,
            Outcome.passed,
            '已解析查询服务的域名',
          );
        }
      } catch (_) {}
      return const CheckResult(
        RuntimeEvent.dns,
        Outcome.failed,
        '域名解析失败，请检查系统 DNS 设置。',
      );
    }

    Future<List<CheckResult>> local() async {
      EngineSnapshot? snapshot;
      try {
        snapshot = await engine.inspect();
      } catch (_) {}
      final core = snapshot?.coreVerified == true;
      final geo = snapshot?.geoVerified == true;
      return [
        CheckResult(
          RuntimeEvent.core,
          core ? Outcome.passed : Outcome.failed,
          core ? '版本及文件校验通过' : '校验失败，请检查安装目录中的内核文件。',
        ),
        CheckResult(
          RuntimeEvent.geo,
          geo ? Outcome.passed : Outcome.failed,
          geo ? '分流数据校验通过' : '请在设置中更新区域数据。',
        ),
      ];
    }

    Future<List<CheckResult>> path() async {
      if (running) {
        const ready = CheckResult(
          RuntimeEvent.intake,
          Outcome.passed,
          '已启用的入口检查通过',
        );
        try {
          final latency = await engine.probeExit();
          if (port == null || engine.mixedPort != port) {
            throw const EngineFailure('入口已变化', step: FailureStep.verifyInbound);
          }
          return [
            ready,
            if (session.mode == RouteMode.direct)
              const CheckResult(
                RuntimeEvent.server,
                Outcome.skipped,
                '直连模式未使用服务器',
              )
            else if (latency != null)
              CheckResult(
                RuntimeEvent.server,
                Outcome.passed,
                '出口可达 · $latency ms',
              )
            else
              const CheckResult(
                RuntimeEvent.server,
                Outcome.failed,
                '未能确认当前服务器出口。',
              ),
          ];
        } on EngineFailure catch (error) {
          if (error.step == FailureStep.verifyExit) {
            return [
              ready,
              CheckResult(
                RuntimeEvent.server,
                error.code == FailureCode.exitTimeout
                    ? Outcome.timeout
                    : Outcome.failed,
                '出口探测失败，请检查服务器和验证地址。',
                failure: error.code,
              ),
            ];
          }
          return [
            CheckResult(
              RuntimeEvent.intake,
              Outcome.failed,
              '入口异常，请检查系统代理和虚拟网卡。',
              failure: error.code,
            ),
            const CheckResult(
              RuntimeEvent.server,
              Outcome.skipped,
              '入口异常，未检查出口',
            ),
          ];
        } catch (_) {
          return const [
            CheckResult(RuntimeEvent.intake, Outcome.failed, '当前会话无法完成检查。'),
          ];
        }
      }
      var intake = const CheckResult(
        RuntimeEvent.intake,
        Outcome.skipped,
        '未连接，未启用入口',
      );
      if (session.proxy) {
        try {
          engine.checkIdleProxy();
          intake = const CheckResult(
            RuntimeEvent.intake,
            Outcome.passed,
            '未发现系统代理或自动代理脚本冲突',
          );
        } catch (_) {
          intake = const CheckResult(
            RuntimeEvent.intake,
            Outcome.failed,
            '请核对 Windows 代理或自动配置脚本。',
          );
        }
      }
      if (session.mode == RouteMode.direct || !current()) {
        return [
          intake,
          const CheckResult(RuntimeEvent.server, Outcome.skipped, '直连模式未使用服务器'),
        ];
      }
      try {
        final pool = ref.read(serverCoordinatorProvider.notifier);
        final result = await pool.diagnoseSelected(
          stillIdle: () => current() && controller.canConfigureServers,
        );
        if (result == null) {
          return [
            intake,
            const CheckResult(
              RuntimeEvent.server,
              Outcome.skipped,
              '未找到可测试的服务器，请检查服务器配置。',
            ),
          ];
        }
        if (result.reachable) {
          return [
            intake,
            CheckResult(
              RuntimeEvent.server,
              Outcome.passed,
              '临时出口可达 · ${result.latencyMs} ms',
            ),
          ];
        }
      } catch (_) {}
      return [
        intake,
        const CheckResult(
          RuntimeEvent.server,
          Outcome.failed,
          '无法验证出口，请检查服务器配置和设备授权。',
        ),
      ];
    }

    try {
      final checks = await Future.wait<List<CheckResult>>([
        if (full) ...[
          local(),
          dns().then((r) => [r]),
          path(),
        ],
        ip().then((r) => [r]),
      ]);
      if (!current()) {
        log.record(event, Outcome.cancelled);
        return [CheckResult(event, Outcome.cancelled, '网络或会话已变化，请重新检测。')];
      }
      final results = checks.expand((items) => items).toList();
      for (final item in results) {
        log.record(item.event, item.outcome, failure: item.failure);
      }
      if (full) {
        final outcome = results.any((item) => item.failed)
            ? Outcome.failed
            : results.any((item) => item.outcome == Outcome.skipped)
            ? Outcome.partial
            : Outcome.passed;
        log.record(event, outcome);
      }
      return results;
    } finally {
      _busy = false;
    }
  }
}
