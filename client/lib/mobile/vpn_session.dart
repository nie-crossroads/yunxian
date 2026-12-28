import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../application/engine.dart';
import '../domain/engine.dart';
import '../domain/session.dart';
import 'overview_session.dart';
import 'profile_sheets.dart';
import 'traffic.dart';
import 'vpn_rules.dart';
import 'vpn_usage.dart';

/// Android owns the service lifetime. Flutter can detach and query it again.
class AndroidNetworkEngine extends NetworkEngine {
  static const channel = MethodChannel('yunxian/vpn');
  int _revision = 0;

  Future<Map<String, dynamic>> snapshot() async =>
      (await channel.invokeMapMethod<String, dynamic>('snapshot'))!;

  static EngineFailure failure(String? code) => switch (code) {
    'unreachable' => const EngineFailure(
      '未能验证隧道，请检查服务器公钥、手机授权和验证地址。',
      code: FailureCode.exitUnreachable,
      step: FailureStep.verifyExit,
    ),
    'rules' => const EngineFailure(
      '无法加载分流规则，请检查应用和区域数据。',
      code: FailureCode.configInvalid,
    ),
    'profile' => const EngineFailure(
      '无法加载服务器资料，请检查地址、网络和本机密钥。',
      code: FailureCode.configInvalid,
    ),
    'revoked' => const EngineFailure(
      '系统已断开 VPN，自动重连已停止。请重新检查授权。',
      code: FailureCode.permissionDenied,
    ),
    'noNetwork' => const EngineFailure(
      '当前没有可用网络，请联网后再连接。',
      code: FailureCode.networkLost,
    ),
    'offline' => const EngineFailure(
      '网络已断开，自动重连已关闭。联网后可手动连接。',
      code: FailureCode.networkLost,
    ),
    'lost' => const EngineFailure(
      'VPN 已失联，请检查网络后重新连接。',
      code: FailureCode.networkLost,
    ),
    'foreground' => const EngineFailure(
      '系统未允许启动 VPN 前台服务。',
      code: FailureCode.permissionDenied,
    ),
    'stop' => const EngineFailure(
      '隧道关闭异常，请在系统 VPN 设置中检查。',
      code: FailureCode.recoveryFailed,
    ),
    _ => const EngineFailure(
      '无法建立 VPN，请检查系统授权后重试。',
      code: FailureCode.tunUnavailable,
    ),
  };

  @override
  Future<void> activate(SessionPlan plan) async {
    if (!plan.tun ||
        plan.proxy ||
        (plan.needsServer && plan.serverId == null)) {
      throw failure('profile');
    }
    final revision = ++_revision;
    try {
      await channel.invokeMethod<void>('connect', plan.serverId ?? '');
      final elapsed = Stopwatch()..start();
      while (revision == _revision) {
        final state = await snapshot();
        if (revision != _revision) break;
        if (const {
              'connected',
              'offline',
              'reconnecting',
            }.contains(state['phase']) &&
            state['id'] == (plan.serverId ?? '')) {
          return;
        }
        if (state['phase'] == 'idle') {
          if (state['failure'] == null) break;
          throw failure(state['failure'] as String?);
        }
        if (elapsed.elapsed > const Duration(seconds: 30)) {
          await stop(plan.sessionId);
          throw failure('unreachable');
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      throw const EngineFailure('已取消连接', code: FailureCode.cancelled);
    } on PlatformException {
      throw failure('start');
    }
  }

  @override
  Future<RecoveryReport?> stop(int sessionId) async {
    ++_revision;
    await channel.invokeMethod<void>('disconnect');
    return null;
  }
}

class VpnSession extends OverviewSession
    implements MobileProfiles, VpnRuleHost {
  VpnSession() {
    unawaited(_load());
    setVisible(true);
  }

  final _engine = AndroidNetworkEngine();
  static const _channel = AndroidNetworkEngine.channel;
  final usage = VpnUsage(_channel);
  Timer? _timer;
  bool _disposed = false;
  int _epoch = 0;
  bool _busy = false;
  bool _refreshing = false;
  bool _ready = false;
  bool _hasSnapshot = false;
  String? _snapshotIssue;
  String _phase = 'idle';
  String? _operation;
  String? _issue;
  String? _nativeIssue;

  @override
  String devicePublicKey = '';
  @override
  List<Map<String, dynamic>> profiles = const [];
  // Loading the encrypted catalog and reattaching to an existing VPN can
  // finish in either order. An active service owns the live selection.
  String? _savedId, _activeId;
  VpnRules _savedRules = const VpnRules();
  RouteMode? _activeMode;
  @override
  String? get selectedId => _activeId ?? _savedId;
  Map<String, dynamic>? get profile =>
      profiles.where((p) => p['id'] == selectedId).firstOrNull;
  bool? _authorized;
  bool otherVpn = false;
  bool _denied = false;
  bool _revoked = false;
  String? _settingsIssue;
  String? get vpnHint {
    if (otherVpn) return '请先在系统设置中断开其他 VPN。';
    if (_revoked) return '系统已断开 VPN，点按重新检查授权。';
    if (_denied) return '未获得系统 VPN 授权，可再次点按申请。';
    return null;
  }

  bool get authorized => _authorized == true;
  String get authorizationLabel => otherVpn
      ? '其他 VPN'
      : switch (_authorized) {
          true => '已授权',
          false => '去授权',
          null => '检查授权',
        };
  bool notifications = false;
  String? _notificationAccess;
  String get notificationLabel => switch (_notificationAccess) {
    'channel' => '渠道关闭',
    'permission' => '未授权',
    'app' => '通知关闭',
    _ => notifications ? '已开启' : '未开启',
  };

  String? get notificationHint => switch (_notificationAccess) {
    'channel' => '点按开启「VPN 连接」通知。',
    'permission' || 'app' => '通知关闭时可在概览断开 VPN。',
    _ => null,
  };
  bool autoReconnect = true;
  bool savingReconnect = false;
  String? networkType;
  String? checkReason;
  DateTime? checkedAt;
  int recoveries = 0, retryIn = 0, attempt = 0;
  int? checkLatency;
  bool get recovering => _phase == 'offline' || _phase == 'reconnecting';
  bool get waitingToRetry =>
      _phase == 'offline' || (_phase == 'reconnecting' && retryIn > 0);
  String? get recoveryNote => switch (_phase) {
    'offline' => '联网后自动恢复，点按电源可停止重连。',
    'reconnecting' when retryIn > 0 => '$retryIn 秒后重试，点按电源可停止重连。',
    'reconnecting' => '正在验证隧道，点按电源可停止重连。',
    _ => null,
  };
  String get networkLabel => switch (networkType) {
    'wifi' => 'Wi-Fi',
    'cellular' => '移动网络',
    'ethernet' => '有线网络',
    'other' => '其他网络',
    _ => _phase == 'offline' ? '无网络' : '检测中',
  };
  String get checkLabel => switch (checkReason) {
    'switch' => '切换网络',
    'resume' => '唤醒检查',
    'online' => '网络恢复',
    'retry' => '重试成功',
    'periodic' => '定期检查',
    _ => '首次连接',
  };

  Future<void> toggleReconnect() async {
    if (_disposed || savingReconnect || !_hasSnapshot) return;
    final next = !autoReconnect;
    savingReconnect = true;
    _changed();
    try {
      await _channel.invokeMethod<void>('setAutoReconnect', next);
      autoReconnect = next;
    } on PlatformException catch (e) {
      throw FormatException(e.message ?? '无法保存自动重连设置。');
    } finally {
      savingReconnect = false;
      _changed();
    }
  }

  @override
  VpnRules get rules => _savedRules.withMode(_activeMode ?? _savedRules.mode);
  List<int> hits = const [];
  bool get direct => rules.mode == RouteMode.direct;
  bool get ready => _ready;
  bool get busy => _busy || !_hasSnapshot;
  bool get canStop =>
      !busy && !idle && _phase != 'stopping' && _operation != '正在断开';
  String? get ruleNotice => busy
      ? (_busy && _ready ? '正在保存设置…' : '正在读取设置…')
      : !_ready
      ? '无法读取分流规则，请重新加载。'
      : recoveryNote;
  @override
  bool get canEditRules => idle && !busy && _ready;

  @override
  Future<void> saveRules(VpnRules value) async {
    if (busy) throw const FormatException('设置正在更新，请稍后重试。');
    if (!canEditRules) throw const FormatException('请先断开连接，再修改分流规则。');
    _busy = true;
    _changed();
    try {
      final saved = await _channel.invokeMapMethod<String, dynamic>(
        'saveRules',
        value.toMap(),
      );
      _savedRules = VpnRules.fromMap(saved!);
      _issue = _nativeIssue = null;
    } on PlatformException catch (e) {
      throw FormatException(e.message ?? '无法保存分流规则。');
    } finally {
      _busy = false;
      _changed();
    }
  }

  @override
  Future<List<Map<String, dynamic>>> listApps() async {
    try {
      final apps = await _channel.invokeListMethod<Map>('listApps');
      return [for (final app in apps!) Map<String, dynamic>.from(app)];
    } on PlatformException catch (e) {
      throw FormatException(e.message ?? '无法读取可用应用。');
    }
  }

  int rx = 0, tx = 0;
  int? latencyMs;
  DateTime? handshake;
  int? _previousMs;
  @override
  final seconds = ValueNotifier(0);
  @override
  final download = List<double>.filled(24, 0, growable: true);
  @override
  final upload = List<double>.filled(24, 0, growable: true);

  @override
  bool get idle => _phase == 'idle' && _operation == null;
  @override
  bool get connected => _phase == 'connected' && _operation == null;
  @override
  String get status =>
      _operation ??
      switch (_phase) {
        'connected' => direct ? '直连中' : '已连接',
        'offline' => '等待网络',
        'reconnecting' => '重连中',
        'connecting' => '正在连接',
        'stopping' => '正在断开',
        _ => busy ? (_busy && _ready ? '正在保存' : '正在读取') : '未连接',
      };
  String? get error =>
      _snapshotIssue ??
      _settingsIssue ??
      _issue ??
      (_denied || otherVpn ? vpnHint : null) ??
      _nativeIssue;
  @override
  String get volume => vpnBytes(rx + tx);

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void setVisible(bool visible) {
    _timer?.cancel();
    if (!visible) return;
    unawaited(refresh());
    usage.refreshIfVisible();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_phase != 'idle' || !_hasSnapshot) unawaited(refresh());
      usage.checkDate();
    });
  }

  void _apply(Map<String, dynamic> state) {
    _hasSnapshot = true;
    usage.refreshIfVisible(state['usageRevision'] as int?);
    _snapshotIssue = null;
    _phase = state['phase'] as String;
    final active = _phase != 'idle';
    final id = state['id'] as String?;
    _activeId = active && id != null && id.isNotEmpty ? id : null;
    _activeMode = active
        ? RouteMode.values.where((m) => m.name == state['mode']).firstOrNull
        : null;
    otherVpn = state['otherVpn'] == true;
    _authorized = otherVpn ? null : state['authorized'] as bool?;
    if (authorized) _denied = false;
    notifications = state['notifications'] == true;
    _notificationAccess = state['notificationAccess'] as String?;
    if (!savingReconnect) {
      autoReconnect = state['autoReconnect'] as bool? ?? true;
    }
    networkType = state['networkType'] as String?;
    checkReason = state['checkReason'] as String?;
    final verified = state['checkedAt'] as int?;
    checkedAt = verified == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(verified);
    checkLatency = state['lastCheckMs'] as int?;
    recoveries = state['recoveries'] as int? ?? 0;
    retryIn = state['retryIn'] as int? ?? 0;
    attempt = state['attempt'] as int? ?? 0;
    final failure = state['failure'] as String?;
    _revoked = failure == 'revoked';
    _nativeIssue = failure == null
        ? null
        : AndroidNetworkEngine.failure(failure).message;
    final live = _phase == 'connected' || recovering;
    hits = live ? List<int>.from(state['hits'] as List? ?? const []) : const [];
    final ms = live ? state['elapsedMs'] as int : 0;
    final last = _previousMs;
    final nextRx = live ? state['rx'] as int : 0;
    final nextTx = live ? state['tx'] as int : 0;
    if (!live || last == null || ms < last) {
      download.fillRange(0, 24, 0);
      upload.fillRange(0, 24, 0);
      _previousMs = live ? ms : null;
    } else if (ms > last) {
      double rate(int delta) => math.max(0, delta) / (ms - last) / 1000;
      download
        ..removeAt(0)
        ..add(rate(nextRx - rx));
      upload
        ..removeAt(0)
        ..add(rate(nextTx - tx));
      _previousMs = ms;
    }
    rx = nextRx;
    tx = nextTx;
    seconds.value = ms ~/ 1000;
    latencyMs = live && !direct ? state['latencyMs'] as int? : null;
    final stamp = state['handshake'] as int?;
    handshake = live && !direct && stamp != null && stamp > 0
        ? DateTime.fromMillisecondsSinceEpoch(stamp)
        : null;
  }

  Future<void> refresh() async {
    if (_disposed || _refreshing || _operation != null) return;
    _refreshing = true;
    final epoch = _epoch;
    try {
      final state = await _engine.snapshot();
      if (!_disposed && epoch == _epoch) _apply(state);
    } on PlatformException {
      if (epoch == _epoch) _snapshotIssue = '无法读取系统 VPN 状态，请稍后重试。';
    } finally {
      _refreshing = false;
      if (epoch != _epoch && _operation == null) unawaited(refresh());
      _changed();
    }
  }

  Future<void> _load() async {
    try {
      await _catalog('catalog');
    } on FormatException catch (e) {
      _issue = e.message;
      _changed();
    }
  }

  Future<void> retryCatalog() async {
    if (!_disposed && !_ready && !busy) await _load();
  }

  Future<void> _catalog(String method, [Object? arguments]) async {
    if (_busy || (method != 'catalog' && !_hasSnapshot)) {
      throw const FormatException('设置正在更新，请稍后重试。');
    }
    if (method != 'catalog' && !idle) {
      throw const FormatException('请先断开连接，再修改服务器资料。');
    }
    _busy = true;
    _changed();
    try {
      final data = (await _channel.invokeMapMethod<String, dynamic>(
        method,
        arguments,
      ))!;
      if (data['rules'] case final Map dataRules) {
        _savedRules = VpnRules.fromMap(dataRules);
      }
      devicePublicKey = data['devicePublicKey'] as String;
      _savedId = data['selectedId'] as String?;
      profiles = [
        for (final p in data['profiles'] as List)
          Map<String, dynamic>.from(p as Map),
      ];
      _ready = true;
      if (method != 'catalog') _nativeIssue = null;
      _issue = null;
    } on PlatformException catch (e) {
      throw FormatException(
        e.code == 'profile' ? e.message ?? '服务器资料有误。' : '无法读写服务器资料。',
      );
    } finally {
      _busy = false;
      _changed();
    }
  }

  @override
  Future<void> saveProfile(Map<String, dynamic> data) => _catalog('save', data);
  @override
  Future<void> selectProfile(String id) => _catalog('select', id);
  @override
  Future<void> removeProfile(String id) => _catalog('remove', id);

  Future<void> _settings(String name) async {
    _settingsIssue = null;
    try {
      await _channel.invokeMethod<void>(name);
      await refresh();
    } on PlatformException {
      _settingsIssue = '无法打开系统设置，请从手机设置进入。';
      _changed();
    }
  }

  Future<void> vpnSettings() => _settings('vpnSettings');
  Future<void> notificationSettings() => _settings('notificationSettings');
  Future<Map<String, dynamic>> diagnose() async {
    await refresh();
    return (await _channel.invokeMapMethod<String, dynamic>('diagnose'))!;
  }

  Future<String> publicIp() async {
    try {
      if (connected &&
          (direct ||
              (profile != null &&
                  (profile!['allowedRoutes'] as String)
                      .split(',')
                      .contains('0.0.0.0/0')))) {
        return (await _channel.invokeMethod<String>('publicIp'))!;
      }
    } on PlatformException {
      throw const FormatException('无法通过当前隧道查询外网 IP。');
    }
    throw const FormatException('请先连接已配置 IPv4 默认路由的服务器。');
  }

  Future<void> authorize() => _start(connect: false);
  Future<void> connect() => _start(connect: true);

  Future<void> _start({required bool connect}) async {
    if (!idle || busy || _disposed) return;
    if (!_ready) {
      await _load();
      if (!_ready || _disposed || !idle || busy) return;
    }
    if (connect && !direct && profile == null) return;
    final epoch = ++_epoch;
    _issue = _nativeIssue = _settingsIssue = null;
    _denied = _revoked = false;
    _operation = authorized && connect ? '正在连接' : '等待授权';
    _changed();
    try {
      final allowed = await _channel.invokeMethod<bool>('authorize');
      if (epoch != _epoch || _disposed) return;
      _authorized = allowed == true;
      if (!authorized) {
        _denied = true;
      } else if (connect) {
        _operation = '正在连接';
        _changed();
        await _engine.activate(
          SessionPlan(
            sessionId: epoch,
            revision: 1,
            mode: rules.mode,
            tun: true,
            proxy: false,
            lan: rules.effectiveLan,
            serverId: direct ? null : selectedId,
            rulesVersion: rules.version,
          ),
        );
      }
    } on EngineFailure catch (e) {
      if (epoch == _epoch && e.code != FailureCode.cancelled) {
        _issue = e.message;
      }
    } on PlatformException catch (e) {
      if (epoch == _epoch && e.code != 'otherVpn') {
        _issue = '系统无法请求 VPN 授权，请检查手机设置。';
      }
    } finally {
      if (epoch == _epoch && !_disposed) {
        _operation = null;
        await refresh();
        _changed();
      }
    }
  }

  Future<void> stop() async {
    if (_disposed || !canStop) return;
    final epoch = ++_epoch;
    _operation = '正在断开';
    _issue = null;
    _changed();
    try {
      await _engine.stop(epoch - 1);
      if (!_disposed) _phase = 'stopping';
    } on PlatformException {
      _issue = '无法确认断开，请检查系统 VPN 设置。';
    } finally {
      _operation = null;
      await refresh();
      _changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    _timer?.cancel();
    usage.dispose();
    super.dispose();
  }
}
