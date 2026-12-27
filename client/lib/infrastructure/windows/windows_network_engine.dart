import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../application/engine.dart';
import '../../domain/engine.dart';
import '../../domain/routing.dart';
import '../../domain/rules.dart';
import '../../domain/server.dart';
import '../../domain/session.dart';
import '../../domain/usage.dart';
import '../mihomo/control_client.dart';
import '../mihomo/core_locator.dart';
import '../mihomo/loopback_ports.dart';
import '../mihomo/mihomo_config.dart';
import '../mihomo/mihomo_process.dart';
import '../platform/recovery_journal.dart';
import '../platform/system_proxy.dart';
import '../platform/windows_process.dart';
import '../platform/windows_registry.dart';
import '../security/device_key_store.dart';
import '../storage/rule_repository.dart';
import '../storage/server_repository.dart';

typedef ControlClientFactory = ControlClient Function(int port, String secret);

/// Maps a failed background exit probe to a retryable session failure so the
/// controller can reconnect or switch servers without killing the app.
EngineFailure classifyExitProbeError(Object error) {
  if (error is ControlApiException) {
    final timedOut =
        error.statusCode == 408 ||
        error.statusCode == 504 ||
        error.message.toLowerCase().contains('timeout');
    return EngineFailure(
      timedOut ? '当前服务器出口探测超时。' : '当前服务器出口已不可用。',
      code: timedOut ? FailureCode.exitTimeout : FailureCode.exitUnreachable,
      step: FailureStep.verifyExit,
      retryable: true,
      cause: error,
    );
  }
  if (error is TimeoutException) {
    return EngineFailure(
      '当前服务器出口探测超时。',
      code: FailureCode.exitTimeout,
      step: FailureStep.verifyExit,
      retryable: true,
      cause: error,
    );
  }
  return EngineFailure(
    '当前服务器出口已不可用。',
    code: FailureCode.exitUnreachable,
    step: FailureStep.verifyExit,
    retryable: true,
    cause: error,
  );
}

class _AttemptAborted implements Exception {
  const _AttemptAborted();
}

typedef _OnlineExit = ({String member, Uri uri, String label});

/// Real Windows adapter around the pinned Mihomo kernel.
///
/// All operations that change process or registry state are serialized. Each
/// `activate`/`stop` bumps an intent token so an in-flight attempt notices it
/// was superseded and restores what it changed before the next command runs.
class WindowsNetworkEngine extends NetworkEngine implements OnlineServerEngine {
  WindowsNetworkEngine({
    required this.paths,
    CoreLocator? locator,
    SystemProxyAdapter? proxy,
    RecoveryJournal? journal,
    FileDeviceKeyStore? keyStore,
    JsonServerRepository? servers,
    JsonRuleRepository? rules,
    CoreProcessLauncher? launcher,
    ProcessInspector? processes,
    ControlClientFactory? clientFactory,
    Future<int> Function()? portAllocator,
    this.hosts = const {},
    this.startupTimeout = const Duration(seconds: 15),
    // A fresh WireGuard handshake can take longer than one retry interval on a
    // high-latency link. The probe is the last step before reporting success,
    // so allow it more time; the session can still be cancelled while waiting.
    this.exitProbeTimeout = const Duration(seconds: 15),
    this.tickInterval = const Duration(seconds: 1),
  }) : locator = locator ?? CoreLocator(paths),
       proxy = proxy ?? SystemProxyAdapter(WindowsRegistryStore()),
       journal = journal ?? RecoveryJournal(paths.journalFile),
       keyStore = keyStore ?? FileDeviceKeyStore(directory: paths.keysDir),
       servers = servers ?? JsonServerRepository(paths.serversFile),
       rules = rules ?? JsonRuleRepository(paths.rulesFile),
       launcher = launcher ?? IoCoreProcessLauncher(),
       processes = processes ?? const WindowsProcessInspector(),
       _ports = LoopbackPorts(portAllocator),
       _clientFactory =
           clientFactory ??
           ((port, secret) => ControlClient(port: port, secret: secret));

  final AppPaths paths;
  final CoreLocator locator;
  final SystemProxyAdapter proxy;
  final RecoveryJournal journal;
  final FileDeviceKeyStore keyStore;
  final JsonServerRepository servers;
  final JsonRuleRepository rules;
  final CoreProcessLauncher launcher;
  final ProcessInspector processes;
  final ControlClientFactory _clientFactory;
  final LoopbackPorts _ports;
  final Map<String, String> hosts;
  final Duration startupTimeout;
  final Duration exitProbeTimeout;
  final Duration tickInterval;

  static const String defaultHealthCheckUrl =
      'https://cp.cloudflare.com/generate_204';

  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  Future<void> _tail = Future<void>.value();
  RandomAccessFile? _sessionLock;
  int _intent = 0;
  RecoveryRecord? _activeRecord;
  CoreProcessHandle? _handle;
  ControlClient? _control;
  Completer<void>? _activationCancelled;
  SessionPlan? _runningPlan;
  EngineReadyEvent? _ready;
  Uri? _runningHealthUri;
  Map<String, _OnlineExit> _onlineExits = const {};
  bool _selectionUncertain = false;
  Timer? _ticker;
  Future<void>? _sampling;
  final Map<CoreProcessHandle, int> _exitCodes = {};
  final List<String> _logRing = [];
  Set<String> _secretsToRedact = const {};
  RecoveryReport? _lastCleanupReport;
  int _lastRxTotal = 0;
  int _lastTxTotal = 0;
  DateTime? _lastSampleAt;
  String _streamId = '';
  int _sampleSequence = 0;
  final Map<String, int> _connRx = {};
  final Map<String, int> _connTx = {};

  /// Tail of redacted kernel output, useful for classifying startup failures.
  List<String> get diagnosticsLog => List.unmodifiable(_logRing);

  @override
  Stream<EngineEvent> get events => _events.stream;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  void _check(int intent) {
    if (intent != _intent) throw const _AttemptAborted();
  }

  void _cancelActivationProbe() {
    final pending = _activationCancelled;
    if (pending == null || pending.isCompleted) return;
    pending.complete();
    _control?.close();
  }

  bool _tryLockSession() {
    if (_sessionLock != null) return true;
    final lockFile = File('${journal.file.path}.lock');
    lockFile.parent.createSync(recursive: true);
    final file = lockFile.openSync(mode: FileMode.append);
    try {
      file.lockSync(FileLock.exclusive);
    } on FileSystemException catch (error) {
      file.closeSync();
      if (error.osError?.errorCode == 33) return false; // ERROR_LOCK_VIOLATION
      rethrow;
    }
    _sessionLock = file;
    return true;
  }

  void _unlockSession() {
    final lock = _sessionLock;
    _sessionLock = null;
    lock?.closeSync();
  }

  static String _randomToken(int bytes) {
    final random = Random.secure();
    final data = List<int>.generate(bytes, (_) => random.nextInt(256));
    return base64Url.encode(data).replaceAll('=', '');
  }

  @override
  Future<EngineSnapshot?> inspect() async {
    final verification = await locator.verify();
    ServerProfile? profile;
    String? serverHost;
    try {
      profile = (await servers.list()).firstOrNull;
      serverHost = profile?.parsedEndpoint.host;
    } on Object {
      // Activation handles invalid or unavailable server configuration.
    }
    return EngineSnapshot(
      engineName: 'Mihomo',
      serverLabel: profile?.label,
      serverHost: serverHost,
      serverCountry: profile?.country,
      coreVersion: verification.manifest?.version,
      coreVerified: verification.binaryOk && verification.versionOk,
      geoVerified: verification.geoOk,
      dataVersion: verification.dataVersion,
      detail: verification.detail,
    );
  }

  @override
  Future<void> activate(SessionPlan plan) {
    final intent = ++_intent;
    _cancelActivationProbe();
    return _serialized(() async {
      if (intent != _intent) {
        throw const EngineFailure(
          '连接已取消',
          code: FailureCode.cancelled,
          step: FailureStep.prepare,
        );
      }
      try {
        if (!_tryLockSession()) {
          throw const EngineFailure(
            '另一个云弦实例正在使用网络引擎，请在原窗口操作。',
            code: FailureCode.sessionInUse,
          );
        }
        await _apply(plan, intent);
      } on _AttemptAborted {
        final report = await _safeCleanup();
        throw EngineFailure(
          '连接已取消',
          code: FailureCode.cancelled,
          step: FailureStep.prepare,
          recovery: report,
        );
      } on EngineFailure catch (failure) {
        var result = failure;
        if (result.code != FailureCode.recoveryPending &&
            result.code != FailureCode.recoveryFailed &&
            result.code != FailureCode.sessionInUse &&
            result.recovery == null) {
          final report = await _safeCleanup();
          result = result.withRecovery(report);
        }
        throw result;
      } catch (error) {
        final report = await _safeCleanup();
        throw EngineFailure(
          '接入失败，请重试。',
          code: FailureCode.unknown,
          step: FailureStep.prepare,
          retryable: true,
          recovery: report,
          cause: error,
        );
      } finally {
        if (_activeRecord == null) _unlockSession();
        await _ports.release();
      }
    });
  }

  @override
  Future<RecoveryReport?> stop(int sessionId) {
    ++_intent;
    _cancelActivationProbe();
    return _serialized(() async {
      try {
        return await _safeCleanup(sampleTraffic: true);
      } finally {
        _unlockSession();
      }
    });
  }

  @override
  Future<RecoveryReport> recoverPending() {
    return _serialized(() async {
      if (_activeRecord != null || _handle != null) {
        return const RecoveryReport.none();
      }
      if (!_tryLockSession()) return const RecoveryReport.none();
      try {
        return await _recoverSavedSession();
      } finally {
        _unlockSession();
      }
    });
  }

  @override
  Future<RecoveryReport> retryRecovery() => recoverPending();

  @override
  int? get mixedPort => _ready == null ? null : _activeRecord?.mixedPort;

  @override
  void checkIdleProxy() => proxy.ensureNoConflict();

  @override
  Future<int?> probeExit() async {
    final control = _control;
    final plan = _runningPlan;
    final uri = _runningHealthUri;
    if (control == null || plan == null || _ready == null) {
      return null;
    }
    final ready = _ready!;
    final record = _activeRecord;
    final handle = _handle;
    try {
      if (ready.effectiveProxy) {
        final port = record?.mixedPort;
        final settings = proxy.observe();
        if (port == null ||
            handle == null ||
            !settings.hasEnabledProxy ||
            settings.serverText != '127.0.0.1:$port') {
          throw const EngineFailure(
            '系统代理入口已变化。',
            code: FailureCode.systemProxyFailed,
            step: FailureStep.verifyInbound,
            retryable: true,
          );
        }
        await _verifyInbound(port, _intent, handle);
      }
      if (ready.effectiveTun) {
        final tun = (await control.configs())['tun'];
        if (tun is! Map || tun['enable'] != true) {
          throw const EngineFailure(
            '虚拟网卡入口已关闭。',
            code: FailureCode.tunUnavailable,
            step: FailureStep.verifyInbound,
            retryable: true,
          );
        }
      }
    } on EngineFailure {
      rethrow;
    } catch (error) {
      throw EngineFailure(
        '无法确认当前会话入口。',
        code: FailureCode.intakeChangeFailed,
        step: FailureStep.verifyInbound,
        retryable: true,
        cause: error,
      );
    }
    if (plan.mode == RouteMode.direct || uri == null) return null;
    try {
      return await control.proxyDelay(
        proxyOutbound,
        url: uri,
        timeout: exitProbeTimeout,
      );
    } on EngineFailure {
      rethrow;
    } catch (error) {
      throw classifyExitProbeError(error);
    }
  }

  @override
  Future<int> probeAlternative(String id, {required Duration timeout}) async {
    final target = _onlineExits[id];
    final control = _control;
    if (target == null || control == null || _ready == null) {
      throw const EngineFailure('备用服务器未加载。', code: FailureCode.configInvalid);
    }
    return control.proxyDelay(target.member, url: target.uri, timeout: timeout);
  }

  @override
  Future<bool> switchServer(
    String id, {
    required int revision,
    required int latencyMs,
  }) {
    final intent = _intent;
    return _serialized(() async {
      final plan = _runningPlan;
      final previous = _onlineExits[plan?.serverId];
      final target = _onlineExits[id];
      final ready = _ready;
      final control = _control;
      const unknown = EngineFailure(
        '无法确认内核当前出口，请重新连接。',
        code: FailureCode.exitUnreachable,
        step: FailureStep.verifyExit,
        retryable: true,
      );
      if (intent != _intent ||
          plan == null ||
          plan.revision != revision ||
          previous == null ||
          target == null ||
          ready == null ||
          control == null) {
        throw unknown;
      }
      _selectionUncertain = true;
      try {
        await control.selectMember(proxyOutbound, target.member);
      } catch (_) {
        // A lost PUT response is ambiguous. Read the actual selection below.
      }
      final String? selected;
      try {
        selected = await control.selectedMember(proxyOutbound);
      } catch (_) {
        throw unknown;
      }
      if (intent != _intent || _ready != ready) throw unknown;
      if (selected == previous.member) {
        _selectionUncertain = false;
        return false;
      }
      if (selected != target.member) throw unknown;
      _runningPlan = plan.withServer(id);
      _runningHealthUri = target.uri;
      _ready = EngineReadyEvent(
        sessionId: ready.sessionId,
        revision: ready.revision,
        mode: ready.mode,
        effectiveTun: ready.effectiveTun,
        effectiveProxy: ready.effectiveProxy,
        streamId: ready.streamId,
        serverLabel: target.label,
        latencyMs: latencyMs,
        intakeWarning: ready.intakeWarning,
      );
      _selectionUncertain = false;
      return true;
    });
  }

  Future<RecoveryReport> _recoverSavedSession() async {
    final RecoveryRecord? record;
    try {
      record = await journal.load();
    } on FileSystemException {
      return RecoveryReport(
        items: const [
          RecoveryItemReport(
            kind: RecoveryItemKind.recoveryJournal,
            state: RecoveryItemState.failed,
            detail: '无法读取恢复记录',
          ),
        ],
        time: DateTime.now(),
        hadJournal: true,
      );
    }
    if (record == null) {
      _lastCleanupReport = null;
      return const RecoveryReport.none();
    }
    return _finishRecovery(record);
  }

  // ---------------------------------------------------------------------------
  // Startup / apply
  // ---------------------------------------------------------------------------

  Future<void> _apply(SessionPlan plan, int intent) async {
    if (!plan.hasIntake) {
      throw const EngineFailure(
        '请选择接入方式',
        code: FailureCode.configInvalid,
        step: FailureStep.prepare,
      );
    }

    final running = _runningPlan;
    final current = _ready;
    final runningHandle = _handle;
    final runningControl = _control;
    final runningRecord = _activeRecord;
    if (running != null &&
        current != null &&
        runningHandle != null &&
        runningControl != null &&
        runningRecord != null &&
        running.sessionId == plan.sessionId &&
        running.mode == plan.mode &&
        running.lan == plan.lan &&
        running.serverId == plan.serverId &&
        running.automaticSelection == plan.automaticSelection &&
        !_selectionUncertain &&
        (plan.mode != RouteMode.rule ||
            running.rulesVersion == plan.rulesVersion) &&
        (!plan.tun || current.effectiveTun) &&
        (!plan.proxy || current.effectiveProxy)) {
      await _removeIntakes(
        plan,
        current,
        runningRecord,
        runningHandle,
        runningControl,
      );
      return;
    }

    // A journal left by a crashed process is resolved before anything new.
    if (_activeRecord == null && _handle == null) {
      final report = await _recoverSavedSession();
      _check(intent);
      if (report.hasPending) {
        throw EngineFailure(
          report.summary,
          code: FailureCode.recoveryPending,
          step: FailureStep.recover,
          retryable: true,
          recovery: report,
        );
      }
    }
    _check(intent);

    CoreVerification verification;
    try {
      verification = await locator.prepareHome();
    } catch (error) {
      throw EngineFailure(
        '区域数据准备失败，请重新获取固定版本的数据文件。',
        code: FailureCode.geoDataMissing,
        step: FailureStep.prepare,
        cause: error,
      );
    }
    _check(intent);
    final verificationFailure = _verificationFailure(verification);
    if (verificationFailure != null) throw verificationFailure;
    final manifest = verification.manifest!;

    PolicyRuleSet ruleSet;
    try {
      ruleSet = await rules.load();
    } catch (error) {
      throw EngineFailure(
        '分流规则文件无法读取或已损坏，已停止接入并保留原文件。',
        code: FailureCode.configInvalid,
        step: FailureStep.prepare,
        cause: error,
      );
    }
    _check(intent);

    ServerProfile? profile;
    String? privateKeyBase64;
    Uri? healthUri;
    final alternatives = <ProbeProxyEntry>[];
    final exits = <String, _OnlineExit>{};
    if (plan.needsServer) {
      List<ServerProfile> profiles;
      try {
        profiles = await servers.list();
      } catch (error) {
        throw EngineFailure(
          '服务器配置文件格式无效，请重新登记服务器。',
          code: FailureCode.configInvalid,
          step: FailureStep.prepare,
          cause: error,
        );
      }
      for (final candidate in profiles) {
        if (plan.serverId == null || candidate.id == plan.serverId) {
          profile = candidate;
          break;
        }
      }
      if (profile == null) {
        throw const EngineFailure(
          '尚未配置个人服务器。请先登记本人部署的服务器。',
          code: FailureCode.serverMissing,
          step: FailureStep.prepare,
        );
      }
      try {
        healthUri = _healthUri(profile);
      } catch (error) {
        throw EngineFailure(
          '服务器配置无效：端点或验证地址格式不正确。',
          code: FailureCode.configInvalid,
          step: FailureStep.prepare,
          cause: error,
        );
      }
      try {
        privateKeyBase64 = await _readKey(profile);
      } on KeyStoreException catch (error) {
        throw EngineFailure(
          error.message,
          code: FailureCode.keyMissing,
          step: FailureStep.prepare,
        );
      } catch (error) {
        throw EngineFailure(
          '无法读取设备密钥，请重新授权该设备。',
          code: FailureCode.keyUnavailable,
          step: FailureStep.prepare,
          cause: error,
        );
      }
      if (plan.automaticSelection) {
        exits[profile.id] = (
          member: firstOnlineMember,
          uri: healthUri,
          label: profile.label,
        );
        final peers = {(profile.publicKey, privateKeyBase64)};
        for (final candidate in profiles) {
          _check(intent);
          if (exits.containsKey(candidate.id)) continue;
          try {
            final uri = _healthUri(candidate);
            validateWireGuardMember(candidate);
            final key = await _readKey(candidate);
            // A duplicate peer would compete for the same WireGuard endpoint.
            if (!peers.add((candidate.publicKey, key))) continue;
            final name = 'YX-ROUTE-${alternatives.length + 2}';
            alternatives.add(
              ProbeProxyEntry(
                name: name,
                server: candidate,
                privateKeyBase64: key,
              ),
            );
            exits[candidate.id] = (
              member: name,
              uri: uri,
              label: candidate.label,
            );
          } catch (_) {
            // A missing backup key must not take down the chosen exit.
            // probeAlternative reports the unavailable member to the UI.
            continue;
          }
        }
      }
    }
    _check(intent);

    // Applying a new plan restarts the kernel; restore the previous session
    // before checking conflicts so our own proxy values do not look foreign.
    if (_activeRecord != null || _handle != null) {
      final report = await _safeCleanup(sampleTraffic: true);
      _check(intent);
      if (report?.hasPending == true) {
        throw EngineFailure(
          '切换配置前无法恢复当前系统设置：${report!.summary}',
          code: FailureCode.recoveryPending,
          step: FailureStep.recover,
          retryable: true,
          recovery: report,
        );
      }
    }
    _check(intent);

    if (plan.proxy) {
      try {
        proxy.ensureNoConflict();
      } on ProxyConflict catch (error) {
        throw EngineFailure(
          error.message,
          code: FailureCode.existingProxyConflict,
          step: FailureStep.prepare,
          retryable: false,
        );
      }
    }
    _check(intent);

    int mixedPort;
    int controllerPort;
    try {
      final ports = await _ports.reserve(check: () => _check(intent));
      mixedPort = ports.mixed;
      controllerPort = ports.controller;
    } on _AttemptAborted {
      rethrow;
    } catch (error) {
      _check(intent);
      throw EngineFailure(
        '无法分配本机回环端口，请检查网络后重试。',
        code: FailureCode.portConflict,
        step: FailureStep.prepare,
        retryable: true,
        cause: error,
      );
    }
    _check(intent);
    final controllerSecret = _randomToken(32);

    await paths.runtimeDir.create(recursive: true);
    final runtime = File(
      '${paths.runtimeDir.path}${Platform.pathSeparator}session-${plan.sessionId}-${plan.revision}-${_randomToken(8)}.yaml',
    );
    final record = RecoveryRecord(
      sessionId: plan.sessionId,
      createdAt: DateTime.now(),
      runtimeFiles: [runtime.path],
      mixedPort: mixedPort,
      tunRequested: plan.tun,
      subKey: plan.proxy ? proxy.subKey : null,
      items: plan.proxy ? proxy.buildItems(port: mixedPort) : const [],
    );
    _activeRecord = record;
    _secretsToRedact = {
      controllerSecret,
      if (privateKeyBase64 != null) privateKeyBase64,
      for (final entry in alternatives) entry.privateKeyBase64,
    };
    try {
      await journal.save(record);
    } catch (error) {
      _activeRecord = null;
      _secretsToRedact = const {};
      throw EngineFailure(
        '无法写入恢复记录，未修改系统设置。',
        code: FailureCode.systemProxyFailed,
        step: FailureStep.prepare,
        retryable: true,
        cause: error,
      );
    }
    String configText;
    try {
      configText = buildMihomoConfig(
        plan: plan,
        server: profile,
        privateKeyBase64: privateKeyBase64,
        alternatives: alternatives,
        mixedPort: mixedPort,
        controllerPort: controllerPort,
        controllerSecret: controllerSecret,
        hosts: hosts,
        rules: ruleSet,
      );
    } catch (error) {
      throw EngineFailure(
        '生成内核配置失败。',
        code: FailureCode.configInvalid,
        step: FailureStep.config,
        cause: error,
      );
    }
    try {
      await runtime.writeAsString(configText, flush: true);
    } catch (error) {
      throw EngineFailure(
        '无法写入临时内核配置。',
        code: FailureCode.configInvalid,
        step: FailureStep.config,
        cause: error,
      );
    }
    _check(intent);

    await _ports.release();
    _check(intent);
    _logRing.clear();
    final CoreProcessHandle handle;
    final kernelStartedAt = DateTime.now().toUtc();
    try {
      handle = await launcher.start(
        executable: locator.binary.path,
        arguments: ['-d', paths.homeDir.path, '-f', runtime.path],
        workingDirectory: paths.homeDir.path,
      );
    } on CoreProcessStartException catch (error) {
      throw EngineFailure(
        '无法启动本机内核，请检查程序文件是否完整。',
        code: FailureCode.coreStartFailed,
        step: FailureStep.startCore,
        retryable: false,
        cause: error,
      );
    }
    _handle = handle;
    _exitCodes.remove(handle);
    unawaited(
      handle.exitCode.then((code) {
        if (_handle != handle) return;
        _exitCodes[handle] = code;
        _maybeLost(handle, code);
      }),
    );
    handle.output.listen((line) {
      if (_handle == handle) _recordLog(line);
    });
    for (final line in handle.recentOutput) {
      _recordLog(line);
    }
    record.core = CoreOwnership(
      pid: handle.pid,
      path: locator.binary.path,
      home: paths.homeDir.path,
    );
    try {
      await journal.save(record);
    } on FileSystemException catch (error) {
      throw EngineFailure(
        '无法保存本机内核的恢复记录。',
        code: FailureCode.recoveryFailed,
        step: FailureStep.startCore,
        cause: error,
        recovery: await _safeCleanup(),
      );
    }
    final control = _clientFactory(controllerPort, controllerSecret);
    _control = control;

    // Wait for the loopback control channel to identify the pinned version.
    final deadline = DateTime.now().add(startupTimeout);
    while (true) {
      _check(intent);
      _throwIfExited(handle);
      try {
        final version = await control.version();
        if ('${version['version'] ?? ''}'.contains(manifest.version)) {
          break;
        }
      } catch (_) {}
      if (DateTime.now().isAfter(deadline)) {
        throw const EngineFailure(
          '本机内核启动超时，请重试。',
          code: FailureCode.coreStartFailed,
          step: FailureStep.startCore,
          retryable: true,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    _check(intent);

    Map<String, dynamic> configs;
    try {
      configs = await control.configs();
    } catch (error) {
      throw EngineFailure(
        '无法读取内核配置状态。',
        code: FailureCode.coreStartFailed,
        step: FailureStep.verifyInbound,
        retryable: true,
        cause: error,
      );
    }
    if (_logRing.any(
      (line) =>
          line.contains('Start Mixed') &&
          line.contains('listen tcp') &&
          line.contains(':$mixedPort:'),
    )) {
      throw const EngineFailure(
        '本机代理端口被占用，请重试。',
        code: FailureCode.portConflict,
        step: FailureStep.verifyInbound,
        retryable: true,
      );
    }
    if (((configs['mixed-port'] as num?)?.toInt() != mixedPort) ||
        configs['mode'] != 'rule') {
      throw const EngineFailure(
        '内核未按预期加载本机入口配置。',
        code: FailureCode.configInvalid,
        step: FailureStep.verifyInbound,
        retryable: true,
      );
    }
    if (plan.needsServer) {
      try {
        final proxies = await control.proxies();
        final map = proxies['proxies'];
        if (map is! Map || !map.containsKey(proxyOutbound)) {
          throw const FormatException('missing proxy outbound');
        }
        if (alternatives.isNotEmpty &&
            map[proxyOutbound]['now'] != firstOnlineMember) {
          throw const FormatException('unexpected initial selection');
        }
      } catch (error) {
        throw EngineFailure(
          '内核配置缺少个人服务器出口。',
          code: FailureCode.configInvalid,
          step: FailureStep.verifyInbound,
          retryable: false,
          cause: error,
        );
      }
    }
    _check(intent);
    await _verifyInbound(mixedPort, intent, handle);

    // The running kernel holds the config in memory. Remove the temporary copy
    // containing key material as soon as it is no longer needed.
    await _deleteRuntimeFile(record, runtime);

    int? latency;
    if (plan.needsServer) {
      latency = await _verifyActivationExit(
        plan,
        control,
        healthUri!,
        handle,
        intent,
      );
      _check(intent);
      _throwIfExited(handle);
    }

    if (plan.tun) {
      try {
        await control.patchConfigs({
          'tun': {
            'enable': true,
            'stack': 'gvisor',
            'auto-route': true,
            'auto-detect-interface': true,
            'dns-hijack': ['any:53'],
            'device': 'Yunxian',
          },
        });
      } catch (error) {
        throw _tunFailure(error);
      }
      var tunOn = false;
      final tunDeadline = DateTime.now().add(
        const Duration(milliseconds: 2500),
      );
      while (DateTime.now().isBefore(tunDeadline)) {
        _check(intent);
        _throwIfExited(handle);
        try {
          final current = await control.configs();
          final tun = current['tun'];
          if (tun is Map && tun['enable'] == true) {
            tunOn = true;
            break;
          }
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (!tunOn) throw _tunFailure(null);
      record.tunActive = true;
      try {
        await journal.save(record);
      } catch (_) {}
    }
    _check(intent);

    if (plan.proxy) {
      try {
        proxy.ensureNoConflict();
      } on ProxyConflict catch (error) {
        throw EngineFailure(
          error.message,
          code: FailureCode.existingProxyConflict,
          step: FailureStep.applyProxy,
          retryable: false,
        );
      }
      try {
        proxy.apply(record);
      } catch (error) {
        throw EngineFailure(
          '无法修改系统代理设置，可能没有权限。',
          code: FailureCode.systemProxyFailed,
          step: FailureStep.applyProxy,
          retryable: false,
          cause: error,
        );
      }
    }
    _check(intent);

    _lastRxTotal = 0;
    _lastTxTotal = 0;
    _lastSampleAt = kernelStartedAt;
    _runningHealthUri = healthUri;
    _onlineExits = alternatives.isEmpty ? const {} : exits;
    _selectionUncertain = false;
    _streamId = _randomToken(12);
    _sampleSequence = 0;
    _connRx.clear();
    _connTx.clear();
    _publishReady(
      plan,
      control,
      EngineReadyEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        mode: plan.mode,
        effectiveTun: plan.tun,
        effectiveProxy: plan.proxy,
        latencyMs: latency,
        serverLabel: profile?.label,
        streamId: _streamId,
      ),
    );
  }

  Uri _healthUri(ServerProfile profile) {
    profile.parsedEndpoint;
    final uri = Uri.parse(profile.healthCheckUrl ?? defaultHealthCheckUrl);
    if ((uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
      throw const FormatException('invalid health check URL');
    }
    return uri;
  }

  Future<String> _readKey(ServerProfile profile) async {
    final raw = await keyStore.resolve(profile.keyRef);
    try {
      if (raw.length != 32) throw const KeyStoreException('设备密钥长度无效');
      return base64.encode(raw);
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<void> _removeIntakes(
    SessionPlan plan,
    EngineReadyEvent current,
    RecoveryRecord record,
    CoreProcessHandle handle,
    ControlClient control,
  ) async {
    var tunOn = current.effectiveTun;
    var proxyOn = current.effectiveProxy;
    EngineFailure? warning;
    if (!plan.tun && tunOn) {
      try {
        await control.patchConfigs({
          'tun': {'enable': false},
        });
      } catch (_) {
        // The request may have been applied before the response was lost.
      }
      final deadline = Stopwatch()..start();
      while (deadline.elapsed < const Duration(seconds: 3)) {
        _throwIfExited(handle);
        try {
          final tun = (await control.configs())['tun'];
          if (tun is Map && tun['enable'] == false) {
            tunOn = false;
            break;
          }
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (tunOn) {
        warning = const EngineFailure(
          '未能确认虚拟网卡已关闭，系统代理仍可使用。',
          code: FailureCode.intakeChangeFailed,
          step: FailureStep.applyTun,
        );
      } else {
        record.tunActive = false;
        record.tunRequested = false;
        try {
          await journal.save(record);
        } on FileSystemException {
          warning = const EngineFailure(
            '虚拟网卡已关闭，但未能更新恢复记录。',
            code: FailureCode.intakeChangeFailed,
            step: FailureStep.applyTun,
          );
        }
      }
    }
    if (!plan.proxy && record.items.any((item) => item.state.unresolved)) {
      try {
        final report = await proxy.restore(journal, record);
        if (report.hasPending) {
          warning = EngineFailure(
            '系统代理仍有项目待恢复，虚拟网卡仍可使用。',
            code: FailureCode.intakeChangeFailed,
            step: FailureStep.applyProxy,
            recovery: report,
          );
        }
        final settings = proxy.observe();
        proxyOn =
            settings.hasEnabledProxy &&
            settings.serverText == '127.0.0.1:${record.mixedPort}';
      } catch (_) {
        warning = EngineFailure(
          '未能确认系统代理已恢复，虚拟网卡仍可使用。',
          code: FailureCode.intakeChangeFailed,
          step: FailureStep.applyProxy,
          recovery: proxy.reportFor(record),
        );
      }
    }
    _throwIfExited(handle);
    _publishReady(
      plan,
      control,
      EngineReadyEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        mode: plan.mode,
        effectiveTun: tunOn,
        effectiveProxy: proxyOn,
        latencyMs: current.latencyMs,
        serverLabel: current.serverLabel,
        streamId: _streamId,
        intakeWarning: warning,
      ),
    );
  }

  // Use one monotonic budget for both probes, including the control channel
  // and pause. A retry never restarts the kernel or changes the chosen exit.
  Future<int> _verifyActivationExit(
    SessionPlan plan,
    ControlClient control,
    Uri uri,
    CoreProcessHandle handle,
    int intent,
  ) async {
    final clock = Stopwatch()..start();
    final cancelled = _activationCancelled = Completer<void>();
    final interrupted = Future.any<void>([
      cancelled.future,
      handle.exitCode.then<void>((_) {}),
    ]);
    const pause = Duration(milliseconds: 150);
    void publish(int attempt, {FailureCode? failure, int? status}) {
      if (_events.isClosed) return;
      _events.add(
        EngineProbeEvent(
          sessionId: plan.sessionId,
          revision: plan.revision,
          attempt: attempt,
          elapsedMs: clock.elapsedMilliseconds,
          failure: failure,
          status: status,
        ),
      );
    }

    try {
      for (var attempt = 1; ; attempt++) {
        _check(intent);
        _throwIfExited(handle);
        final remaining = exitProbeTimeout - clock.elapsed;
        final allowance = attempt == 1 ? remaining * (2 / 3) : remaining;
        try {
          if (allowance.inMilliseconds < 1) throw TimeoutException('exit');
          final delay = await Future.any<int?>([
            control.proxyDelay(proxyOutbound, url: uri, timeout: allowance),
            interrupted.then<int?>((_) => null),
          ]).timeout(remaining);
          _check(intent);
          _throwIfExited(handle);
          if (delay == null) throw _startFailure(handle);
          if (clock.elapsed > exitProbeTimeout) throw TimeoutException('exit');
          publish(attempt);
          _recordLog(
            'activation_exit attempt=$attempt elapsed_ms=${clock.elapsedMilliseconds} result=ok',
          );
          return delay;
        } on _AttemptAborted {
          rethrow;
        } on EngineFailure {
          rethrow;
        } catch (error) {
          _check(intent);
          _throwIfExited(handle);
          final failure = _activationFailure(error);
          publish(
            attempt,
            failure: failure.code,
            status: error is ControlApiException ? error.statusCode : null,
          );
          final retry =
              attempt == 1 &&
              failure.retryable &&
              failure.code != FailureCode.networkLost &&
              exitProbeTimeout - clock.elapsed > pause;
          final source = switch (error) {
            ControlApiException() => 'api_${error.statusCode}',
            TimeoutException() => 'control_timeout',
            SocketException() => 'socket_${error.osError?.errorCode ?? 0}',
            HttpException() => 'http',
            FormatException() => 'invalid_response',
            _ => 'unknown',
          };
          _recordLog(
            'activation_exit attempt=$attempt elapsed_ms=${clock.elapsedMilliseconds} '
            'result=${failure.code.id} source=$source retry=$retry',
          );
          if (!retry) throw failure;
          await interrupted.timeout(pause, onTimeout: () {});
        }
      }
    } finally {
      _activationCancelled = null;
    }
  }

  EngineFailure _activationFailure(Object error) {
    // Error bodies and transport exceptions can contain the probe URL. Keep
    // only the fixed classification and numeric status in diagnostics.
    final status = error is ControlApiException ? error.statusCode : null;
    final (code, message, retryable) = switch (error) {
      ControlApiException(statusCode: 401 || 403) => (
        FailureCode.permissionDenied,
        '本机内核控制接口拒绝授权，请检查运行环境。',
        false,
      ),
      ControlApiException(statusCode: < 500 && != 408) || FormatException() => (
        FailureCode.configInvalid,
        '出口验证请求或内核响应无效，请检查配置。',
        false,
      ),
      SocketException(osError: OSError(errorCode: 10050 || 10051)) => (
        FailureCode.networkLost,
        '网络连接已断开。',
        true,
      ),
      TimeoutException() || ControlApiException(statusCode: 408 || 504) => (
        FailureCode.exitTimeout,
        '验证个人服务器出口超时，请检查网络和设备授权。',
        true,
      ),
      ControlApiException()
          when error.message.toLowerCase().contains('timeout') =>
        (FailureCode.exitTimeout, '验证个人服务器出口超时，请检查网络和设备授权。', true),
      _ => (
        FailureCode.exitUnreachable,
        '无法通过个人服务器出口访问验证目标，请检查服务器、密钥和端点。',
        status != null || error is SocketException || error is HttpException,
      ),
    };
    return EngineFailure(
      message,
      code: code,
      step: FailureStep.verifyExit,
      retryable: retryable,
      cause: status == null ? code.id : ControlApiException(status, code.id),
    );
  }

  void _publishReady(
    SessionPlan plan,
    ControlClient control,
    EngineReadyEvent event,
  ) {
    _runningPlan = plan;
    _ready = event;
    _startTrafficTicker(control, plan);
    if (!_events.isClosed) _events.add(event);
  }

  EngineFailure? _verificationFailure(CoreVerification verification) {
    final manifest = verification.manifest;
    if (manifest == null) {
      return const EngineFailure(
        '未找到固定版本的本机内核，请重新安装云弦或运行资源抓取脚本。',
        code: FailureCode.coreMissing,
        step: FailureStep.prepare,
      );
    }
    if (!verification.binaryOk) {
      return EngineFailure(
        verification.binaryDetail ?? '本机内核文件校验失败。',
        code: verification.binaryDetail?.contains('未找到') == true
            ? FailureCode.coreMissing
            : FailureCode.coreChecksum,
        step: FailureStep.prepare,
      );
    }
    if (!verification.versionOk) {
      return EngineFailure(
        verification.detail,
        code: FailureCode.coreVersion,
        step: FailureStep.prepare,
      );
    }
    for (final geo in verification.geo) {
      if (!geo.ok) {
        return EngineFailure(
          geo.detail ?? '区域数据校验失败。',
          code: (geo.detail?.contains('缺少') ?? false)
              ? FailureCode.geoDataMissing
              : FailureCode.geoDataChecksum,
          step: FailureStep.prepare,
        );
      }
    }
    return null;
  }

  void _throwIfExited(CoreProcessHandle handle) {
    if (_exitCodes.containsKey(handle)) throw _startFailure(handle);
  }

  EngineFailure _startFailure(CoreProcessHandle handle) {
    final code = _exitCodes[handle];
    final log = _logRing.join('\n').toLowerCase();
    if (_looksLikePermission(log)) {
      return const EngineFailure(
        '本机内核没有所需权限。虚拟网卡需要管理员权限；可关闭虚拟网卡后使用系统代理。',
        code: FailureCode.permissionDenied,
        step: FailureStep.startCore,
        retryable: false,
      );
    }
    if (log.contains('address already in use') ||
        log.contains('bind:') && log.contains('in use')) {
      return const EngineFailure(
        '本机端口被占用，请稍后重试。',
        code: FailureCode.portConflict,
        step: FailureStep.startCore,
        retryable: true,
      );
    }
    if (log.contains('parse config') ||
        log.contains('configure') && log.contains('yaml') ||
        log.contains('initial configuration') && log.contains('error')) {
      return const EngineFailure(
        '内核配置校验失败。',
        code: FailureCode.configInvalid,
        step: FailureStep.startCore,
        retryable: false,
      );
    }
    return EngineFailure(
      code == null ? '本机内核意外退出。' : '本机内核启动失败（退出码 $code）。',
      code: FailureCode.coreStartFailed,
      step: FailureStep.startCore,
      retryable: true,
    );
  }

  bool _looksLikePermission(String log) =>
      log.contains('access is denied') ||
      log.contains('access denied') ||
      log.contains('permission denied') ||
      log.contains('operation not permitted') ||
      log.contains('requires administrator') ||
      log.contains('run as administrator');

  EngineFailure _tunFailure(Object? cause) {
    final log = _logRing.join('\n').toLowerCase();
    if (_looksLikePermission(log)) {
      return EngineFailure(
        '虚拟网卡需要管理员权限，当前未能启用。可关闭虚拟网卡后仅使用系统代理。',
        code: FailureCode.permissionDenied,
        step: FailureStep.applyTun,
        retryable: false,
        cause: cause,
      );
    }
    return EngineFailure(
      '虚拟网卡未能启用，请检查 Wintun 驱动和管理员权限。',
      code: FailureCode.tunUnavailable,
      step: FailureStep.applyTun,
      retryable: false,
      cause: cause,
    );
  }

  Future<void> _verifyInbound(
    int port,
    int intent,
    CoreProcessHandle handle,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (true) {
      _check(intent);
      _throwIfExited(handle);
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(milliseconds: 400),
        );
        socket.destroy();
        return;
      } catch (_) {}
      if (DateTime.now().isAfter(deadline)) {
        throw const EngineFailure(
          '本机代理入口未就绪，请检查端口是否被占用。',
          code: FailureCode.portConflict,
          step: FailureStep.verifyInbound,
          retryable: true,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> _deleteRuntimeFile(RecoveryRecord record, File file) async {
    try {
      await _removeRuntimeFile(file);
    } on FileSystemException catch (error) {
      throw EngineFailure(
        '无法删除临时内核配置，已停止接入并将重试清理。',
        code: FailureCode.configInvalid,
        step: FailureStep.config,
        cause: error,
      );
    }
    record.runtimeFiles.remove(file.path);
    await journal.save(record);
  }

  Future<void> _removeRuntimeFile(File file) async {
    try {
      await file.delete();
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      if (code != 2 && code != 3) rethrow; // File or path not found on Windows.
    }
  }

  // ---------------------------------------------------------------------------
  // Traffic sampling
  // ---------------------------------------------------------------------------

  void _startTrafficTicker(ControlClient control, SessionPlan plan) {
    _ticker?.cancel();
    _ticker = Timer.periodic(tickInterval, (_) {
      unawaited(_sampleTraffic(control, plan));
    });
  }

  Future<void> _sampleTraffic(ControlClient control, SessionPlan plan) async {
    if (_sampling != null ||
        _control != control ||
        _ready?.revision != plan.revision) {
      return;
    }
    final sample = _readTraffic(control, plan);
    _sampling = sample;
    try {
      await sample;
    } finally {
      _sampling = null;
    }
  }

  Future<void> _readTraffic(ControlClient control, SessionPlan plan) async {
    try {
      final json = await control.connections().timeout(
        const Duration(seconds: 2),
      );
      if (_control != control || _ready?.revision != plan.revision) return;
      final rx = (json['downloadTotal'] as num?)?.toInt();
      final tx = (json['uploadTotal'] as num?)?.toInt();
      if (rx == null || tx == null || rx < 0 || tx < 0) return;
      final now = DateTime.now().toUtc();
      final previousAt = _lastSampleAt;
      var downRate = 0;
      var upRate = 0;
      var rxDelta = 0;
      var txDelta = 0;
      if (previousAt != null) {
        rxDelta = rx >= _lastRxTotal ? rx - _lastRxTotal : rx;
        txDelta = tx >= _lastTxTotal ? tx - _lastTxTotal : tx;
        final ms = now.difference(previousAt).inMilliseconds;
        if (ms > 0) {
          downRate = (rxDelta * 1000 / ms).round();
          upRate = (txDelta * 1000 / ms).round();
        }
      }
      final connections = _parseConnections(json['connections']);
      _lastRxTotal = rx;
      _lastTxTotal = tx;
      _lastSampleAt = now;
      _sampleSequence++;
      final snapshot = TrafficSnapshot(
        downBytesPerSecond: downRate,
        upBytesPerSecond: upRate,
        rxTotal: rx,
        txTotal: tx,
      );
      if (!_events.isClosed && _streamId.isNotEmpty) {
        _events.add(
          EngineTrafficEvent(
            sessionId: plan.sessionId,
            revision: plan.revision,
            traffic: snapshot,
            streamId: _streamId,
            sequence: _sampleSequence,
            startedAt: previousAt ?? now,
            sampledAt: now,
            rxDelta: rxDelta,
            txDelta: txDelta,
            connections: connections.connections,
            appDeltas: connections.appDeltas,
          ),
        );
      }
    } catch (_) {
      // A failed sample is not fatal; the process exit watcher handles loss.
    }
  }

  ({List<ActiveConnection> connections, List<AppTrafficDelta> appDeltas})
  _parseConnections(Object? raw) {
    final connections = <ActiveConnection>[];
    final appRx = <String, int>{};
    final appTx = <String, int>{};
    final seen = <String>{};
    if (raw is List) {
      for (final entry in raw) {
        if (entry is! Map) continue;
        final item = Map<String, Object?>.from(entry);
        final id = '${item['id'] ?? ''}';
        if (id.isEmpty || !seen.add(id)) continue;
        final metadata = item['metadata'] is Map
            ? Map<String, Object?>.from(item['metadata'] as Map)
            : const <String, Object?>{};
        final processName = metadata['process'] as String? ?? '';
        final process = processName.isNotEmpty
            ? processName
            : metadata['processPath'] as String? ?? '';
        final app = _processName(process, fallback: '未识别应用');
        final upload = (item['upload'] as num?)?.toInt() ?? 0;
        final download = (item['download'] as num?)?.toInt() ?? 0;
        final prevRx = _connRx[id] ?? 0;
        final prevTx = _connTx[id] ?? 0;
        final dRx = download >= prevRx ? download - prevRx : 0;
        final dTx = upload >= prevTx ? upload - prevTx : 0;
        _connRx[id] = download;
        _connTx[id] = upload;
        if (dRx > 0) appRx[app] = (appRx[app] ?? 0) + dRx;
        if (dTx > 0) appTx[app] = (appTx[app] ?? 0) + dTx;
        final chains = item['chains'];
        final outbound = chains is List && chains.isNotEmpty
            ? (chains.contains(proxyOutbound)
                  ? proxyOutbound
                  : '${chains.first}')
            : '未知出口';
        final host = '${metadata['host'] ?? ''}';
        final destination =
            '${metadata['destinationIP'] ?? ''}:${metadata['destinationPort'] ?? ''}';
        connections.add(
          ActiveConnection(
            id: id,
            app: process.isEmpty ? '未识别来源' : app,
            host: host.isEmpty ? '' : host,
            destination: destination == ':' ? '' : destination,
            network: '${metadata['network'] ?? ''}',
            rule: '${item['rule'] ?? ''}',
            rulePayload: item['rulePayload'] as String?,
            outbound: outbound,
            uploadBytes: upload,
            downloadBytes: download,
          ),
        );
      }
    }
    _connRx.removeWhere((key, _) => !seen.contains(key));
    _connTx.removeWhere((key, _) => !seen.contains(key));
    final apps = <String>{...appRx.keys, ...appTx.keys};
    final sorted = apps.toList()
      ..sort(
        (a, b) => ((appRx[b] ?? 0) + (appTx[b] ?? 0)).compareTo(
          (appRx[a] ?? 0) + (appTx[a] ?? 0),
        ),
      );
    connections.sort(
      (a, b) => (b.uploadBytes + b.downloadBytes).compareTo(
        a.uploadBytes + a.downloadBytes,
      ),
    );
    return (
      connections: connections.take(80).toList(growable: false),
      appDeltas: [
        for (final app in sorted)
          AppTrafficDelta(
            app: app,
            rxBytes: appRx[app] ?? 0,
            txBytes: appTx[app] ?? 0,
          ),
      ],
    );
  }

  static String _processName(String raw, {required String fallback}) {
    var value = raw.trim();
    if (value.isEmpty) return fallback;
    final parts = value.split(RegExp(r'[\\/]'));
    value = parts.last.trim().toLowerCase();
    return value.isEmpty ? fallback : value;
  }

  // ---------------------------------------------------------------------------
  // Logging with redaction
  // ---------------------------------------------------------------------------

  void _recordLog(String line) {
    final sanitized = _sanitize(line);
    if (sanitized.isEmpty) return;
    _logRing.add(sanitized);
    if (_logRing.length > 200) _logRing.removeAt(0);
  }

  String _sanitize(String line) {
    var result = line;
    for (final secret in _secretsToRedact) {
      if (secret.isNotEmpty) result = result.replaceAll(secret, '<redacted>');
    }
    result = result.replaceAllMapped(
      RegExp(
        r'(private-key|secret|authorization|password)\s*[:=]\s*[^\s,}]+',
        caseSensitive: false,
      ),
      (match) => '${match.group(1)}: <redacted>',
    );
    return result;
  }

  // ---------------------------------------------------------------------------
  // Cleanup and crash recovery
  // ---------------------------------------------------------------------------

  void _maybeLost(CoreProcessHandle handle, int code) {
    if (_handle != handle) return;
    final ready = _ready;
    if (ready == null) return;
    _ready = null;
    unawaited(
      _handleUnexpectedExit(handle, code, ready.sessionId, ready.revision),
    );
  }

  Future<void> _handleUnexpectedExit(
    CoreProcessHandle handle,
    int code,
    int sessionId,
    int revision,
  ) async {
    final report = await _serialized(() async {
      if (_handle != handle) return _lastCleanupReport;
      try {
        return await _safeCleanup();
      } finally {
        _unlockSession();
      }
    });
    if (!_events.isClosed) {
      _events.add(
        EngineLostEvent(
          sessionId: sessionId,
          revision: revision,
          failure: EngineFailure(
            '本机内核意外退出（退出码 $code）。',
            code: FailureCode.coreExited,
            step: FailureStep.running,
            retryable: true,
            recovery: report,
          ),
        ),
      );
    }
  }

  Future<RecoveryReport?> _safeCleanup({bool sampleTraffic = false}) async {
    _ticker?.cancel();
    _ticker = null;
    final control = _control;
    final plan = _runningPlan;
    if (sampleTraffic && control != null && plan != null) {
      await _sampling;
      await _sampleTraffic(control, plan);
    }
    _ready = null;
    _runningPlan = null;
    _runningHealthUri = null;
    _onlineExits = const {};
    _streamId = '';
    _sampleSequence = 0;
    _connRx.clear();
    _connTx.clear();
    _control = null;
    final handle = _handle;
    _handle = null;
    _secretsToRedact = const {};
    final record = _activeRecord;
    _activeRecord = null;
    if (record == null) return _lastCleanupReport;

    // Release both inputs before terminating a running kernel.
    if (control != null && record.tunActive) {
      try {
        await control
            .patchConfigs({
              'tun': {'enable': false},
            })
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        // Stopping the kernel also releases TUN.
      }
    }
    control?.close();
    try {
      return await _finishRecovery(record, handle: handle);
    } finally {
      _exitCodes.remove(handle);
    }
  }

  Future<RecoveryReport> _finishRecovery(
    RecoveryRecord record, {
    CoreProcessHandle? handle,
  }) async {
    if (record.items.isNotEmpty) {
      final adapter = record.subKey == null || record.subKey == proxy.subKey
          ? proxy
          : SystemProxyAdapter(proxy.registry, subKey: record.subKey!);
      try {
        await adapter.restore(journal, record);
      } catch (_) {
        // Unresolved proxy entries remain in the record for the next pass.
      }
    }

    var coreStopped = false;
    var skippedForeign = false;
    final core = record.core;
    if (handle != null) {
      try {
        handle.kill();
        await handle.exitCode.timeout(const Duration(seconds: 5));
        coreStopped = true;
      } catch (_) {
        // Retain the PID so recovery can retry with a new process handle.
      }
    } else if (core != null) {
      try {
        switch (await processes.ownership(core.pid, core.path)) {
          case ProcessOwnership.owned:
            coreStopped = await processes.terminate(core.pid, core.path);
          case ProcessOwnership.missing:
            record.core = null;
          case ProcessOwnership.foreign:
            skippedForeign = true;
            record.core = null;
          case ProcessOwnership.unknown:
            break;
        }
      } catch (_) {
        // Keep the recorded owner when its status could not be determined.
      }
    }
    if (coreStopped) record.core = null;
    if (record.core == null) record.tunActive = false;

    final remaining = <String>[];
    for (final path in record.runtimeFiles) {
      try {
        await _removeRuntimeFile(File(path));
      } on FileSystemException {
        remaining.add(path);
      }
    }
    record.runtimeFiles = remaining;

    final items = [
      for (final item in record.items) item.toReport(),
      if (record.core != null)
        const RecoveryItemReport(
          kind: RecoveryItemKind.coreProcess,
          state: RecoveryItemState.failed,
          detail: '未能确认本机内核已经退出',
        ),
      if (remaining.isNotEmpty)
        const RecoveryItemReport(
          kind: RecoveryItemKind.runtimeConfig,
          state: RecoveryItemState.failed,
          detail: '无法删除临时内核配置',
        ),
    ];
    try {
      if (items.any((item) => item.unresolved)) {
        record.state = 'pending-recovery';
        await journal.save(record);
      } else {
        await journal.clear();
      }
    } on FileSystemException {
      items.add(
        const RecoveryItemReport(
          kind: RecoveryItemKind.recoveryJournal,
          state: RecoveryItemState.failed,
          detail: '无法更新或删除恢复记录',
        ),
      );
    }
    final report = RecoveryReport(
      items: items,
      time: DateTime.now(),
      hadJournal: true,
      coreStopped: coreStopped,
      skippedForeignProcess: skippedForeign,
    );
    _lastCleanupReport = report;
    return report;
  }
}
