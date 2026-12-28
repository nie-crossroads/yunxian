import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/mobile/mobile_app.dart';
import 'package:yunxian/mobile/vpn_session.dart';

/// The service can change phase independently of Flutter, including while the
/// system permission activity or the foreground notification is visible.
class _VpnPlatform {
  _VpnPlatform(WidgetTester tester, {this.empty = false}) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      AndroidNetworkEngine.channel,
      _handle,
    );
  }

  final bool empty;
  final calls = <String>[];
  final handshake = DateTime(2026, 12, 25, 12, 0, 30);
  final deviceKey = base64.encode(List<int>.filled(32, 7));
  String phase = 'idle';
  String? failure;
  bool? authorized;
  bool grant = true;
  Completer<bool>? permission;
  Completer<void>? load, write;
  String? mode;
  String server = 'phone';
  bool readFailure = false;
  bool autoReconnect = true, preferenceFailure = false;
  int retryIn = 0;
  int elapsedMs = 12500, rx = 1500000, tx = 10000;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'saveRules':
        await write?.future;
        final data = Map<String, dynamic>.from(call.arguments as Map);
        return {...data, 'version': (data['version'] as int) + 1};
      case 'save':
      case 'catalog':
        if (call.method == 'save') await write?.future;
        await load?.future;
        if (readFailure) {
          throw PlatformException(code: 'profile', message: '读取失败');
        }
        return {
          'devicePublicKey': deviceKey,
          'selectedId': empty ? null : 'phone',
          'profiles': [
            if (!empty)
              {
                'id': 'phone',
                'label': '自用服务器',
                'endpoint': 'vpn.example:51820',
                'publicKey': base64.encode(List<int>.filled(32, 8)),
                'addresses': '10.0.0.7/32',
                'allowedRoutes': '10.0.0.0/24',
                'dns': '',
              },
            if (server == 'active') {'id': 'active', 'label': '正在使用的服务器'},
          ],
        };
      case 'usage':
        return {
          'today': '2026-12-25',
          'retention': 30,
          'monthBytes': 0,
          'labels': {},
          'dates': [],
          'days': {},
          'revision': 0,
        };
      case 'setAutoReconnect':
        if (preferenceFailure) {
          throw PlatformException(code: 'preference', message: '保存失败');
        }
        autoReconnect = call.arguments as bool;
        return null;
      case 'snapshot':
        final active = const {
          'connected',
          'offline',
          'reconnecting',
        }.contains(phase);
        return {
          'phase': phase,
          'networkType': phase == 'offline' ? null : 'wifi',
          'autoReconnect': autoReconnect,
          'retryIn': retryIn,
          'id': phase == 'idle' ? null : server,
          'mode': phase == 'idle' ? null : mode,
          'authorized': authorized,
          'notifications': true,
          'failure': failure,
          'elapsedMs': active ? elapsedMs : 0,
          'rx': active ? rx : 0,
          'tx': active ? tx : 0,
          'latencyMs': active ? 57 : null,
          'handshake': active ? handshake.millisecondsSinceEpoch : null,
        };
      case 'authorize':
        authorized = await permission?.future ?? grant;
        return authorized;
      case 'connect':
        if (authorized != true || call.arguments != 'phone') {
          throw StateError('Wrong authorization or id');
        }
        phase = 'connecting';
        failure = null;
        return null;
      case 'disconnect':
        phase = 'idle';
        return null;
      default:
        throw UnsupportedError(call.method);
    }
  }

  Future<VpnSession> session(WidgetTester tester) async {
    final session = VpnSession()..setVisible(false);
    addTearDown(session.dispose);
    await tester.pump();
    expect(session.idle, phase == 'idle');
    return session;
  }
}

Future<void> _openApp(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(320, 640);
  tester.view.padding = const FakeViewPadding(top: 32, bottom: 18);
  tester.platformDispatcher.textScaleFactorTestValue = 1.4;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(const MobileApp());
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('断网和重试期间保持计时、流量和编辑锁，恢复后沿用同一会话', (tester) async {
    final platform = _VpnPlatform(tester)..phase = 'connected';
    final session = await platform.session(tester);
    platform
      ..phase = 'offline'
      ..elapsedMs = 18000;
    await session.refresh();
    expect(session.status, '等待网络');
    expect(session.connected, isFalse);
    expect(session.canStop, isTrue);
    expect(session.canEditRules, isFalse);
    expect(session.networkLabel, '无网络');
    expect(session.rx, 1500000);
    expect(session.seconds.value, 18);
    platform
      ..phase = 'reconnecting'
      ..retryIn = 8;
    await session.refresh();
    expect(session.status, '重连中');
    expect(session.ruleNotice, contains('8 秒后重试'));
    expect(session.canEditRules, isFalse);
    platform
      ..phase = 'connected'
      ..rx += 700
      ..elapsedMs = 27000;
    await session.refresh();
    expect(session.networkLabel, 'Wi-Fi');
    expect(session.connected, isTrue);
    expect(session.rx, 1500700);
    expect(session.seconds.value, 27);
    expect(platform.calls, isNot(contains('connect')));
  });

  testWidgets('后台恢复时可停止重连，回到前台不会再次启动', (tester) async {
    final platform = _VpnPlatform(tester)
      ..phase = 'reconnecting'
      ..retryIn = 4;
    await _openApp(tester);
    expect(find.text('重连中'), findsOneWidget);
    expect(find.textContaining('4 秒后重试'), findsOneWidget);
    expect(find.text('00:00:12'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('power')));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('未连接'), findsOneWidget);
    expect(platform.calls.where((c) => c == 'disconnect'), hasLength(1));
    expect(platform.calls, isNot(contains('connect')));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('设置开关读写原生偏好，写入失败保留原值', (tester) async {
    final platform = _VpnPlatform(tester)..autoReconnect = false;
    final session = await platform.session(tester);
    expect(session.autoReconnect, isFalse);
    await session.toggleReconnect();
    expect(platform.autoReconnect, isTrue);
    await session.refresh();
    expect(session.autoReconnect, isTrue);
    platform.preferenceFailure = true;
    await expectLater(session.toggleReconnect(), throwsFormatException);
    expect(session.savingReconnect, isFalse);
    expect(session.autoReconnect, isTrue);
  });

  testWidgets('自动重连关闭时提示断网，手动重试入口可用', (tester) async {
    final platform = _VpnPlatform(tester)
      ..autoReconnect = false
      ..failure = 'offline';
    final session = await platform.session(tester);
    expect(session.error, contains('自动重连已关闭'));
    expect(session.idle, isTrue);
    expect(session.canStop, isFalse);
    expect(platform.calls, isNot(contains('connect')));
  });

  testWidgets('规则保存期间电源暂不可用，切换页面不误报连接或发出断开', (tester) async {
    final platform = _VpnPlatform(tester)..write = Completer<void>();
    await _openApp(tester);
    await tester.tap(find.text('直连'));
    await tester.pumpAndSettle();
    expect(find.text('正在保存'), findsOneWidget);
    final power = find.byKey(const ValueKey('power'));
    expect(tester.widget<GestureDetector>(power).onTap, isNull);
    await tester.tap(power, warnIfMissed: false);
    await tester.tap(find.byKey(const ValueKey('tab-rules')));
    await tester.pumpAndSettle();
    expect(find.textContaining('请先断开'), findsNothing);
    expect(find.textContaining('正在保存'), findsOneWidget);
    platform.write!.complete();
    await tester.pumpAndSettle();
    expect(find.text('直连模式下始终开启'), findsOneWidget);
    expect(platform.calls, isNot(contains('disconnect')));
    expect(platform.calls, isNot(contains('authorize')));
    expect(platform.calls, isNot(contains('connect')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('资料和规则写入互斥，写入完成前不能授权、连接或误断开', (tester) async {
    final platform = _VpnPlatform(tester);
    final session = await platform.session(tester);
    for (final rules in [true, false]) {
      platform.write = Completer<void>();
      final pending = rules
          ? session.saveRules(session.rules.withMode(RouteMode.global))
          : session.saveProfile(session.profile!);
      expect(session.busy, isTrue);
      expect(session.canEditRules, isFalse);
      await session.authorize();
      await session.connect();
      await session.stop();
      await expectLater(
        session.saveProfile(session.profile!),
        throwsFormatException,
      );
      await expectLater(
        session.saveRules(session.rules),
        throwsFormatException,
      );
      platform.write!.complete();
      await pending;
      expect(session.canEditRules, isTrue);
    }
    expect(platform.calls.where((name) => name == 'saveRules'), hasLength(1));
    expect(platform.calls.where((name) => name == 'save'), hasLength(1));
    expect(platform.calls, isNot(contains('authorize')));
    expect(platform.calls, isNot(contains('connect')));
    expect(platform.calls, isNot(contains('disconnect')));
  });

  testWidgets('恢复直连时先用原生模式，迟到的资料不能覆盖会话或触发断开', (tester) async {
    final platform = _VpnPlatform(tester)
      ..phase = 'connected'
      ..mode = 'direct'
      ..server = ''
      ..load = Completer<void>();
    await _openApp(tester);
    expect(find.text('直连中'), findsOneWidget);
    expect(find.text('添加个人服务器'), findsNothing);
    final power = find.byKey(const ValueKey('power'));
    expect(tester.widget<GestureDetector>(power).onTap, isNull);
    await tester.tap(power, warnIfMissed: false);
    platform.load!.complete();
    await tester.pumpAndSettle();
    expect(find.text('直连中'), findsOneWidget);
    expect(tester.widget<GestureDetector>(power).onTap, isNotNull);
    await tester.tap(find.byKey(const ValueKey('tab-traffic')));
    await tester.pumpAndSettle();
    expect(find.text('最近握手'), findsNothing);
    expect(find.text('连接验证耗时'), findsNothing);
    expect(platform.calls, isNot(contains('disconnect')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('原生活跃服务器和模式优先，回到空闲时恢复已保存的选择', (tester) async {
    final platform = _VpnPlatform(tester)
      ..phase = 'connected'
      ..server = 'active'
      ..mode = 'global';
    final session = VpnSession()..setVisible(false);
    addTearDown(session.dispose);
    await tester.pump();
    expect(session.profile?['label'], '正在使用的服务器');
    expect(session.rules.mode, RouteMode.global);
    platform.phase = 'idle';
    await session.refresh();
    expect(session.profile?['label'], '自用服务器');
    expect(session.rules.mode, RouteMode.rule);
  });

  testWidgets('加载资料失败后可以重试，不误启动连接或打开空表单', (tester) async {
    final platform = _VpnPlatform(tester)..readFailure = true;
    await _openApp(tester);
    expect(find.text('读取失败'), findsOneWidget);
    platform.readFailure = false;
    await tester.tap(find.byKey(const ValueKey('power')));
    await tester.pumpAndSettle();
    expect(find.text('自用服务器'), findsOneWidget);
    expect(find.text('读取失败'), findsNothing);
    expect(platform.calls, isNot(contains('authorize')));
    expect(platform.calls, isNot(contains('connect')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('默认进入正式模式，未登记时点电源可打开表单，不申请授权或连接', (tester) async {
    final platform = _VpnPlatform(tester, empty: true);
    await _openApp(tester);
    expect(find.text('离线演示'), findsNothing);
    expect(find.text('未连接'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('power')));
    await tester.pumpAndSettle();
    expect(find.text(platform.deviceKey), findsOneWidget);
    final add = find.text('添加服务器');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('profile-label')), findsOneWidget);
    expect(platform.calls, isNot(contains('authorize')));
    expect(platform.calls, isNot(contains('connect')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('已有原生连接时窄屏大字四页恢复真实数据，不重新授权或建立隧道', (tester) async {
    final platform = _VpnPlatform(tester)
      ..authorized = true
      ..phase = 'connected';
    await _openApp(tester);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('自用服务器'), findsOneWidget);
    expect(find.text('00:00:12'), findsOneWidget);
    for (final (tab, expected) in const [
      ('traffic', '1.51 MB'),
      ('rules', '10.0.0.0/24'),
      ('settings', 'VPN 授权'),
      ('overview', '自用服务器'),
    ]) {
      await tester.tap(find.byKey(ValueKey('tab-$tab')));
      await tester.pumpAndSettle();
      expect(find.text(expected), findsOneWidget);
      expect(find.text('离线演示'), findsNothing);
      expect(tester.takeException(), isNull);
    }
    expect(platform.calls, isNot(contains('authorize')));
    expect(platform.calls, isNot(contains('connect')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('系统在重连期间撤销 VPN 后清零，手动授权前不会重启会话', (tester) async {
    final platform = _VpnPlatform(tester)
      ..authorized = true
      ..phase = 'reconnecting';
    final session = await platform.session(tester);
    expect(session.recovering, isTrue);
    platform
      ..phase = 'idle'
      ..authorized = false
      ..failure = 'revoked';
    session.setVisible(true);
    await tester.pump(const Duration(seconds: 35));
    expect(session.vpnHint, contains('重新检查授权'));
    expect(session.error, contains('自动重连已停止'));
    expect(session.authorized, isFalse);
    expect(session.seconds.value, 0);
    expect(session.rx + session.tx, 0);
    expect(session.idle, isTrue);
    expect(platform.calls, isNot(contains('authorize')));
    expect(platform.calls, isNot(contains('connect')));
    platform.failure = null;
    await session.authorize();
    expect(session.vpnHint, isNull);
    expect(session.error, isNull);
    expect(platform.calls, isNot(contains('connect')));
  });

  testWidgets('拒绝授权后不下发连接，回到空闲并说明原因', (tester) async {
    final platform = _VpnPlatform(tester)..grant = false;
    final session = await platform.session(tester);
    await session.connect();
    expect(platform.calls, contains('authorize'));
    expect(platform.calls, isNot(contains('connect')));
    expect(session.idle, isTrue);
    expect(session.authorized, isFalse);
    expect(session.error, contains('授权'));
  });

  testWidgets('等待授权时重复连接被忽略，取消后迟到的允许结果不能启动隧道', (tester) async {
    final grant = Completer<bool>();
    final platform = _VpnPlatform(tester)..permission = grant;
    final session = await platform.session(tester);
    final pending = session.connect();
    await tester.pump();
    expect(session.idle, isFalse);
    await session.connect();
    expect(platform.calls.where((name) => name == 'authorize'), hasLength(1));
    await session.stop();
    grant.complete(true);
    await pending;
    expect(session.idle, isTrue);
    expect(session.error, isNull);
    expect(platform.calls, isNot(contains('connect')));
  });

  for (final failure in <String?>[null, 'unreachable']) {
    final scenario = failure == null ? '通知取消后静默回到空闲' : '验证不可达时提示失败';
    testWidgets('连接中$scenario，不显示已连接', (tester) async {
      final platform = _VpnPlatform(tester);
      final session = await platform.session(tester);
      final pending = session.connect();
      await tester.pump();
      expect(
        platform.phase,
        'connecting',
        reason: '${platform.calls} ${session.error} ${session.status}',
      );
      expect(session.connected, isFalse);
      platform
        ..phase = 'idle'
        ..failure = failure;
      await tester.pump(const Duration(seconds: 1));
      await pending;
      expect(session.idle, isTrue);
      expect(session.connected, isFalse);
      expect(session.rx + session.tx, 0);
      expect(session.error, failure == null ? isNull : contains('隧道'));
    });
  }

  testWidgets('仅在原生验证完成后读取握手和收发计数，断开后清空速率与时长', (tester) async {
    final platform = _VpnPlatform(tester);
    final session = await platform.session(tester);
    final pending = session.connect();
    await tester.pump();
    expect(session.connected, isFalse);
    expect(session.handshake, isNull);
    expect(session.seconds.value, 0);
    platform.phase = 'connected';
    await tester.pump(const Duration(seconds: 1));
    await pending;
    expect(session.connected, isTrue);
    expect(session.seconds.value, 12);
    expect(session.handshake, platform.handshake);
    expect(session.latencyMs, 57);
    expect(session.rx, platform.rx);
    expect(session.tx, platform.tx);
    platform
      ..rx += 1000000
      ..tx += 100000
      ..elapsedMs += 1000;
    await session.refresh();
    expect(session.download.last, 1);
    expect(session.upload.last, closeTo(.1, .0001));
    await session.stop();
    expect(platform.calls, contains('disconnect'));
    expect(session.idle, isTrue);
    expect(session.seconds.value, 0);
    expect(session.rx + session.tx, 0);
    expect(session.handshake, isNull);
    expect(session.latencyMs, isNull);
    expect(session.download, everyElement(0));
    expect(session.upload, everyElement(0));
  });
}
