/// Failure classification and recovery models shared by the engine adapter,
/// session controller and UI. Only safe, already-redacted values belong here.
library;

enum FailureCode {
  coreMissing('core_missing'),
  coreChecksum('core_checksum'),
  coreVersion('core_version'),
  geoDataMissing('geo_data_missing'),
  geoDataChecksum('geo_data_checksum'),
  permissionDenied('permission_denied'),
  portConflict('port_conflict'),
  existingProxyConflict('existing_proxy_conflict'),
  sessionInUse('session_in_use'),
  recoveryPending('recovery_pending'),
  recoveryFailed('recovery_failed'),
  serverMissing('server_missing'),
  keyMissing('key_missing'),
  keyUnavailable('key_unavailable'),
  exitUnreachable('exit_unreachable'),
  exitTimeout('exit_timeout'),
  networkLost('network_lost'),
  coreStartFailed('core_start_failed'),
  coreExited('core_exited'),
  configInvalid('config_invalid'),
  systemProxyFailed('system_proxy_failed'),
  tunUnavailable('tun_unavailable'),
  intakeChangeFailed('intake_change_failed'),
  cancelled('cancelled'),
  unknown('unknown');

  const FailureCode(this.id);
  final String id;
}

enum FailureStep {
  prepare('prepare'),
  config('config'),
  startCore('start_core'),
  verifyInbound('verify_inbound'),
  verifyExit('verify_exit'),
  applyTun('apply_tun'),
  applyProxy('apply_proxy'),
  recover('recover'),
  running('running');

  const FailureStep(this.id);
  final String id;
}

enum RecoveryItemState {
  pending('pending'),
  restored('restored'),
  externalChanged('external_changed'),
  failed('failed');

  const RecoveryItemState(this.id);
  final String id;

  bool get unresolved => this == pending || this == failed;

  static RecoveryItemState parse(String? id) => values.firstWhere(
    (state) => state.id == id,
    orElse: () => RecoveryItemState.failed,
  );
}

enum RecoveryItemKind {
  proxyEnable('proxy_enable', '系统代理开关'),
  proxyServer('proxy_server', '系统代理地址'),
  proxyOverride('proxy_override', '代理例外列表'),
  autoConfigUrl('auto_config_url', '自动配置脚本'),
  coreProcess('core_process', '本机内核进程'),
  runtimeConfig('runtime_config', '临时内核配置'),
  recoveryJournal('recovery_journal', '恢复记录');

  const RecoveryItemKind(this.id, this.label);
  final String id;
  final String label;

  static RecoveryItemKind parse(String id) => values.firstWhere(
    (kind) => kind.id == id,
    orElse: () => RecoveryItemKind.proxyEnable,
  );
}

class RecoveryItemReport {
  const RecoveryItemReport({
    required this.kind,
    required this.state,
    this.detail,
  });

  final RecoveryItemKind kind;
  final RecoveryItemState state;
  final String? detail;

  bool get unresolved => state.unresolved;
  String get label => kind.label;

  Map<String, Object?> toJson() => {
    'kind': kind.id,
    'state': state.id,
    if (detail != null) 'detail': detail,
  };

  factory RecoveryItemReport.fromJson(Map<String, Object?> json) =>
      RecoveryItemReport(
        kind: RecoveryItemKind.parse(json['kind'] as String? ?? ''),
        state: RecoveryItemState.parse(json['state'] as String?),
        detail: json['detail'] as String?,
      );
}

/// Result of one cleanup or crash-recovery pass.
class RecoveryReport {
  const RecoveryReport({
    required this.items,
    required this.time,
    this.hadJournal = false,
    this.coreStopped = false,
    this.skippedForeignProcess = false,
    this.message,
  });

  const RecoveryReport.none()
    : items = const [],
      time = null,
      hadJournal = false,
      coreStopped = false,
      skippedForeignProcess = false,
      message = null;

  factory RecoveryReport.fromJson(Map<String, Object?> json) => RecoveryReport(
    items: [
      for (final item in (json['items'] as List? ?? const []))
        RecoveryItemReport.fromJson(Map<String, Object?>.from(item as Map)),
    ],
    time: DateTime.tryParse(json['time'] as String? ?? ''),
    hadJournal: json['hadJournal'] as bool? ?? false,
    coreStopped: json['coreStopped'] as bool? ?? false,
    skippedForeignProcess: json['skippedForeignProcess'] as bool? ?? false,
    message: json['message'] as String?,
  );

  final List<RecoveryItemReport> items;
  final DateTime? time;
  final bool hadJournal;
  final bool coreStopped;

  /// True when a recorded kernel PID now belongs to another program, so it was
  /// deliberately left untouched.
  final bool skippedForeignProcess;
  final String? message;

  bool get hasPending => items.any((item) => item.unresolved);

  /// True when something was changed or needed recovery, but nothing is left
  /// for the user to fix.
  bool get recoveredSomething => hadJournal && !hasPending;

  String get summary {
    if (!hadJournal) return '无需恢复';
    if (hasPending) {
      final labels = items
          .where((item) => item.unresolved)
          .map((item) => item.label)
          .join('、');
      return '以下项目尚未恢复：$labels';
    }
    final external = items.any(
      (item) => item.state == RecoveryItemState.externalChanged,
    );
    if (external) return '已恢复云弦的更改；检测到你后来修改的项目并已保留';
    if (skippedForeignProcess) return '已恢复系统设置；记录了已不属于云弦的进程，未终止';
    return '已恢复上次会话的系统设置';
  }

  Map<String, Object?> toJson() => {
    'items': [for (final item in items) item.toJson()],
    if (time != null) 'time': time!.toUtc().toIso8601String(),
    'hadJournal': hadJournal,
    'coreStopped': coreStopped,
    'skippedForeignProcess': skippedForeignProcess,
    if (message != null) 'message': message,
  };
}

class EngineFailure implements Exception {
  const EngineFailure(
    this.message, {
    this.code = FailureCode.unknown,
    this.step = FailureStep.prepare,
    this.retryable = false,
    this.recovery,
    this.cause,
  });

  /// User-facing, already-safe message.
  final String message;
  final FailureCode code;
  final FailureStep step;
  final bool retryable;

  /// Cleanup outcome produced while handling the failure, if cleanup ran.
  final RecoveryReport? recovery;

  /// Internal detail for tests/diagnostics. Never contains keys or credentials.
  final Object? cause;

  String get safeMessage => message;
  bool get recoveryPending => recovery?.hasPending ?? false;

  EngineFailure withRecovery(RecoveryReport? report) => EngineFailure(
    message,
    code: code,
    step: step,
    retryable: retryable,
    recovery: report,
    cause: cause,
  );

  EngineFailure withMessage(String nextMessage) => EngineFailure(
    nextMessage,
    code: code,
    step: step,
    retryable: retryable,
    recovery: recovery,
    cause: cause,
  );

  Map<String, Object?> toDiagnostics() => {
    'code': code.id,
    'step': step.id,
    'retryable': retryable,
    if (recovery != null) 'recovery': recovery!.toJson(),
  };

  @override
  String toString() => 'EngineFailure(${code.id}@${step.id}: $message)';
}

class EngineSnapshot {
  const EngineSnapshot({
    required this.engineName,
    this.coreVersion,
    this.coreVerified = false,
    this.geoVerified = false,
    this.dataVersion,
    this.detail,
    this.pendingRecovery,
    this.serverLabel,
    this.serverHost,
    this.serverCountry,
  });

  final String engineName;
  final String? coreVersion;
  final bool coreVerified;
  final bool geoVerified;
  final String? dataVersion;
  final String? detail;
  final RecoveryReport? pendingRecovery;
  final String? serverLabel;
  final String? serverHost;
  final String? serverCountry;

  bool get ready => coreVerified && geoVerified;
}
