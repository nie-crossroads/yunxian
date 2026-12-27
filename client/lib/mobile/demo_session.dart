import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../domain/session.dart';
import 'overview_session.dart';
import 'rules.dart';

typedef DemoServer = ({String name, String country, int delay, String ip});

/// Stage 7.1 only. No platform services, credentials, or persistent state.
class DemoSession extends OverviewSession {
  DemoSession() {
    _server = servers.first;
    rules.addListener(_modeChanged);
    _startSampling();
  }

  final servers = <DemoServer>[
    (name: '悉尼 · 个人服务器', country: '澳大利亚', delay: 128, ip: '203.0.113.18'),
    (name: '新加坡 · 备用服务器', country: '新加坡', delay: 82, ip: '198.51.100.16'),
  ];
  DemoServer? _server;
  DemoServer? get server => _server;
  late final rules = MobileRules(canUseServer: () => idle || server != null);
  RouteMode _lastMode = RouteMode.rule;
  bool get direct => rules.mode == RouteMode.direct;
  SessionPhase _phase = SessionPhase.running;
  @override
  bool get idle => _phase == SessionPhase.idle;
  @override
  bool get connected => _phase == SessionPhase.running;
  @override
  String get status => connected
      ? (direct ? '直连中' : '已连接')
      : idle
      ? '未连接'
      : '正在连接';
  bool authorized = true;
  bool autoReconnect = true;
  final logs = ['已连接悉尼服务器', '已获得 VPN 授权'];

  @override
  final seconds = ValueNotifier(5168);
  double _volume = 2360;
  @override
  String get volume => _volume == 0
      ? '0 MB'
      : _volume < 1000
      ? '${_volume.toStringAsFixed(2)} MB'
      : '${(_volume / 1000).toStringAsFixed(2)} GB';
  @override
  final download = <double>[
    7,
    7.9,
    7.1,
    9.7,
    8.6,
    9.1,
    10.3,
    8.7,
    10.6,
    12,
    9.8,
    8.9,
    7.9,
    8.8,
    9.6,
    8.2,
    8.8,
    11.7,
    10.6,
    13.8,
    12.7,
    11.2,
    13.5,
    12.68,
  ];
  @override
  final upload = <double>[
    .45,
    .54,
    .4,
    .67,
    .6,
    .59,
    .75,
    .55,
    .65,
    .8,
    1.17,
    .95,
    .9,
    .6,
    .82,
    .61,
    .74,
    .92,
    .6,
    .55,
    .81,
    .79,
    1.32,
    1.24,
  ];
  final _random = math.Random();
  Timer? _pending, _ticker;
  bool _visible = true;

  void _record(String message) {
    logs.insert(0, message);
    if (logs.length > 12) logs.removeLast();
  }

  void _modeChanged() {
    if (_lastMode != rules.mode) {
      _lastMode = rules.mode;
      _record('已切换至${rules.mode.label}模式');
    }
    notifyListeners();
  }

  @override
  void setVisible(bool visible) {
    _visible = visible;
    _startSampling();
  }

  void _startSampling() {
    _ticker?.cancel();
    if (!_visible || !connected) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      for (final series in [download, upload]) {
        final rate =
            (.38 +
                _random.nextDouble() * .9 +
                math.cos(seconds.value / 5).abs() * .19) *
            (series == download ? 10 : 1);
        series
          ..removeAt(0)
          ..add(rate);
        _volume += rate;
      }
      seconds.value++;
    });
  }

  void stop() {
    _pending?.cancel();
    _ticker?.cancel();
    _phase = SessionPhase.idle;
    _volume = 0;
    download.fillRange(0, download.length, 0);
    upload.fillRange(0, upload.length, 0);
    seconds.value = 0;
    _record('已断开连接');
    notifyListeners();
  }

  void connect() {
    if (!idle || !authorized || (!direct && server == null)) return;
    _phase = SessionPhase.connecting;
    _pending = Timer(const Duration(milliseconds: 1500), () {
      _phase = SessionPhase.running;
      _record(direct ? '已进入直连模式' : '已连接 ${server!.name}');
      _startSampling();
      notifyListeners();
    });
    notifyListeners();
  }

  void authorize(bool allow) {
    authorized = allow;
    if (!allow && !idle) stop();
    _record(allow ? '已获得 VPN 授权' : '未获得 VPN 授权');
    notifyListeners();
  }

  void toggleAutoReconnect() {
    autoReconnect = !autoReconnect;
    notifyListeners();
  }

  void choose(DemoServer item) {
    if (!idle || !servers.contains(item)) return;
    _server = item;
    notifyListeners();
  }

  void remove(DemoServer item) {
    if (!idle) return;
    servers.remove(item);
    if (item == _server) _server = servers.firstOrNull;
    notifyListeners();
  }

  void add(String alias) {
    if (!idle) return;
    servers.add((name: alias, country: '演示地区', delay: 106, ip: '192.0.2.48'));
    choose(servers.last);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _pending?.cancel();
    rules.dispose();
    super.dispose();
  }
}
