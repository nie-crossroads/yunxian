import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../application/engine.dart';
import '../domain/engine.dart';
import '../domain/session.dart';
import 'overview_session.dart';
import 'profile_sheets.dart';

String vpnBytes(int bytes) {
  if (bytes == 0) return '0 MB';
  if (bytes < 1000) return '$bytes B';
  if (bytes < 1000000) return '${(bytes / 1000).toStringAsFixed(1)} KB';
  if (bytes < 1000000000) return '${(bytes / 1e6).toStringAsFixed(2)} MB';
  return '${(bytes / 1e9).toStringAsFixed(2)} GB';
}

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
    'profile' => const EngineFailure(
      '无法加载服务器资料，请检查地址、网络和本机密钥。',
      code: FailureCode.configInvalid,
    ),
    'revoked' => const EngineFailure(
      '系统已断开 VPN，请重新检查授权。',
      code: FailureCode.permissionDenied,
    ),
    'lost' => const EngineFailure(
      'WireGuard 隧道已停止。',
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
        plan.mode != RouteMode.global ||
        plan.serverId == null) {
      throw failure('profile');
    }
    final revision = ++_revision;
    try {
      await channel.invokeMethod<void>('connect', plan.serverId);
      final elapsed = Stopwatch()..start();
      while (revision == _revision) {
        final state = await snapshot();
        if (revision != _revision) break;
        if (state['phase'] == 'connected' && state['id'] == plan.serverId) {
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

class VpnSession extends OverviewSession implements MobileProfiles {
  VpnSession() {
    unawaited(_load());
    setVisible(true);
  }

  final _engine = AndroidNetworkEngine();
  static const _channel = AndroidNetworkEngine.channel;
  Timer? _timer;
  bool _disposed = false;
  int _epoch = 0;
  bool _busy = false;
  bool _refreshing = false;
  bool _ready = false;
  String _phase = 'idle';
  String? _operation;
  String? _issue;
  String? _nativeIssue;

  @override
  String devicePublicKey = '';
  @override
  List<Map<String, dynamic>> profiles = const [];
  @override
  String? selectedId;
  Map<String, dynamic>? get profile =>
      profiles.where((p) => p['id'] == selectedId).firstOrNull;
  bool? _authorized;
  bool get authorized => _authorized == true;
  String get authorizationLabel => switch (_authorized) {
    true => '已授权',
    false => '去授权',
    null => '检查授权',
  };
  bool notifications = false;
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
  bool get idle => _phase == 'idle' && _operation == null && !_busy;
  @override
  bool get connected => _phase == 'connected' && _operation == null;
  @override
  String get status =>
      _operation ??
      switch (_phase) {
        'connected' => '已连接',
        'connecting' => '正在连接',
        'stopping' => '正在断开',
        _ => '未连接',
      };
  String? get error => _issue ?? _nativeIssue;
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
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_phase != 'idle') unawaited(refresh());
    });
  }

  void _apply(Map<String, dynamic> state) {
    _phase = state['phase'] as String;
    _authorized = state['authorized'] as bool?;
    notifications = state['notifications'] == true;
    final failure = state['failure'] as String?;
    _nativeIssue = failure == null
        ? null
        : AndroidNetworkEngine.failure(failure).message;
    final live = _phase == 'connected';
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
    latencyMs = live ? state['latencyMs'] as int? : null;
    final stamp = state['handshake'] as int?;
    handshake = live && stamp != null && stamp > 0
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
      _issue = '无法读取系统 VPN 状态，请稍后重试。';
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

  Future<void> _catalog(String method, [Object? arguments]) async {
    if (_busy || (method != 'catalog' && !idle)) {
      throw const FormatException('请先断开连接，再修改服务器资料。');
    }
    _busy = true;
    try {
      final data = (await _channel.invokeMapMethod<String, dynamic>(
        method,
        arguments,
      ))!;
      devicePublicKey = data['devicePublicKey'] as String;
      selectedId = data['selectedId'] as String?;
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
    try {
      await _channel.invokeMethod<void>(name);
    } on PlatformException {
      _issue = '无法打开系统设置，请从手机设置进入。';
      _changed();
    }
  }

  Future<void> vpnSettings() => _settings('vpnSettings');
  Future<void> notificationSettings() => _settings('notificationSettings');
  Future<String> publicIp() async {
    try {
      if (connected &&
          profile != null &&
          (profile!['allowedRoutes'] as String)
              .split(',')
              .contains('0.0.0.0/0')) {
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
    if (!idle || _disposed) return;
    if (!_ready) {
      await _load();
      if (!_ready || _disposed || !idle) return;
    }
    if (connect && profile == null) return;
    final epoch = ++_epoch;
    _issue = _nativeIssue = null;
    _operation = authorized ? '正在连接' : '等待授权';
    _changed();
    try {
      final allowed = await _channel.invokeMethod<bool>('authorize');
      if (epoch != _epoch || _disposed) return;
      _authorized = allowed == true;
      if (!authorized) {
        _issue = '未获得系统 VPN 授权，可再次点按申请。';
      } else if (connect) {
        _operation = '正在连接';
        _changed();
        await _engine.activate(
          SessionPlan(
            sessionId: epoch,
            revision: 1,
            mode: RouteMode.global,
            tun: true,
            proxy: false,
            lan: false,
            serverId: selectedId,
          ),
        );
      }
    } on EngineFailure catch (e) {
      if (epoch == _epoch && e.code != FailureCode.cancelled) {
        _issue = e.message;
      }
    } on PlatformException {
      if (epoch == _epoch) _issue = '系统无法请求 VPN 授权，请检查手机设置。';
    } finally {
      if (epoch == _epoch && !_disposed) {
        _operation = null;
        await refresh();
        _changed();
      }
    }
  }

  Future<void> stop() async {
    if (_disposed || _operation == '正在断开') return;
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
    super.dispose();
  }
}
