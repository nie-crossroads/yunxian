import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/mobile/components.dart';
import 'package:yunxian/mobile/overview.dart';
import 'package:yunxian/mobile/profile_sheets.dart';
import 'package:yunxian/mobile/vpn_pages.dart';
import 'package:yunxian/mobile/vpn_session.dart';

String _publicKey(int seed) =>
    base64.encode(List<int>.generate(32, (i) => seed + i));

class _Profiles extends ChangeNotifier implements MobileProfiles {
  @override
  final devicePublicKey = _publicKey(1);
  @override
  bool idle = true;
  @override
  String? selectedId;
  @override
  final profiles = <Map<String, dynamic>>[];
  int saves = 0;
  String? error;
  Completer<void>? pending;

  @override
  Future<void> saveProfile(Map<String, dynamic> data) async {
    saves++;
    await pending?.future;
    if (error != null) throw FormatException(error!);
    selectedId = data['id'] ?? 'generated';
    profiles.removeWhere((p) => p['id'] == selectedId);
    profiles.add({...data, 'id': selectedId});
    notifyListeners();
  }

  @override
  Future<void> selectProfile(String id) async {
    selectedId = id;
    notifyListeners();
  }

  @override
  Future<void> removeProfile(String id) async {
    profiles.removeWhere((p) => p['id'] == id);
    selectedId = profiles.firstOrNull?['id'];
    notifyListeners();
  }

  void lock() {
    idle = false;
    notifyListeners();
  }
}

Map<String, dynamic> _profile(String id) => {
  'id': id,
  'label': id,
  'endpoint': 'vpn.example:51820',
  'publicKey': _publicKey(5),
  'addresses': '10.0.0.7/32',
  'allowedRoutes': '10.0.0.0/24',
  'dns': '',
  'probeHost': '10.0.0.1',
  'probePort': 8080,
  'mtu': 1340,
  'persistentKeepalive': 16,
};

Future<_Profiles> _open(WidgetTester tester, {bool populated = false}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(320, 640);
  addTearDown(tester.view.reset);
  final session = _Profiles();
  addTearDown(session.dispose);
  if (populated) {
    session.profiles.addAll([_profile('甲'), _profile('乙')]);
    session.selectedId = '甲';
  }
  await tester.pumpWidget(
    MaterialApp(
      theme: const MobileColors(true).theme(),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showProfileSheet(context, session),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, '打开');
  return session;
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label).last;
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _type(WidgetTester tester, String field, String text) async {
  final target = find.byKey(ValueKey('profile-$field'));
  await tester.ensureVisible(target);
  await tester.enterText(target, text);
  await tester.pumpAndSettle();
}

class _Android {
  final calls = <String>[];
  final profile = _profile('个人服务器');
  bool empty = false;
  bool diagnosticError = false;
  final checks = <String, dynamic>{
    'engine': true,
    'data': true,
    'path': 'wifi',
    'dns': true,
    'vpnInterface': false,
  };
  Map<String, dynamic>? rules;
  final snapshot = <String, dynamic>{
    'phase': 'idle',
    'authorized': false,
    'notifications': false,
    'elapsedMs': 3723000,
    'rx': 1500000,
    'tx': 50000,
    'latencyMs': 37,
    'handshake': DateTime(2026, 12, 25, 10, 15, 30).millisecondsSinceEpoch,
  };
  late final VpnSession session;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'catalog':
      case 'save':
        return {
          'devicePublicKey': _publicKey(1),
          'profiles': [if (!empty) profile],
          'selectedId': empty ? null : profile['id'],
          if (rules != null) 'rules': rules,
        };
      case 'snapshot':
        return snapshot;
      case 'diagnose':
        if (diagnosticError) throw PlatformException(code: 'diagnose');
        return checks;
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
      case 'authorize':
        snapshot['authorized'] = true;
        return true;
      case 'saveRules':
        final data = Map<String, dynamic>.from(call.arguments as Map);
        rules = {...data, 'version': (data['version'] as int) + 1};
        return rules;
      case 'connect':
        expect(call.arguments, '');
        snapshot.addAll({'phase': 'connected', 'id': call.arguments});
        return null;
      case 'disconnect':
        snapshot.addAll({'phase': 'idle', 'id': null});
        return null;
      case 'notificationSettings':
        snapshot['notifications'] = true;
        return null;
      case 'vpnSettings':
        return null;
      case 'publicIp':
        return '192.0.2.19';
      default:
        throw UnsupportedError(call.method);
    }
  }

  void prepare(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      AndroidNetworkEngine.channel,
      _handle,
    );
    session = VpnSession()..setVisible(false);
    addTearDown(session.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  Future<void> show(WidgetTester tester, Widget Function() page) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: const MobileColors(false).theme(),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 15),
            child: ListenableBuilder(
              listenable: session,
              builder: (_, _) => page(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Widget settings() => VpnSettingsPage(session: session, onTheme: () {});
}

void main() {
  testWidgets('概览选择直连后无需服务器即可启动，规则页同步模式并锁定编辑', (tester) async {
    final android = _Android()
      ..empty = true
      ..prepare(tester);
    final session = android.session;
    await android.show(
      tester,
      () => SizedBox(
        height: 620,
        child: OverviewPage(
          header: const SizedBox(height: 60),
          session: session,
          onTraffic: () {},
          onRules: () {},
        ),
      ),
    );
    await _tap(tester, '直连');
    expect(find.text('直连模式'), findsOneWidget);
    expect(android.rules?['mode'], 'direct');
    await tester.tap(find.byKey(const ValueKey('power')));
    await tester.pumpAndSettle();
    expect(find.text('直连中'), findsOneWidget);
    expect(find.text('添加服务器'), findsNothing);
    expect(
      android.calls,
      containsAllInOrder(['saveRules', 'authorize', 'connect']),
    );
    await android.show(tester, () => VpnRoutesPage(session: session));
    expect(find.text('直连模式下始终开启'), findsOneWidget);
    expect(find.textContaining('请先断开连接'), findsOneWidget);
    expect(find.text('规则版本 v1'), findsOneWidget);
    await session.stop();
    await tester.pumpAndSettle();
    await _tap(tester, '默认');
    expect(session.direct, isFalse);
    expect(android.rules?['version'], 2);
  });

  testWidgets('网络诊断只检查本机，刷新可发现离线和区域数据不可读', (tester) async {
    final android = _Android()..prepare(tester);
    await android.show(tester, android.settings);
    await _tap(tester, '网络诊断');
    expect(find.text('Wi-Fi'), findsOneWidget);
    expect(find.text('已加载'), findsOneWidget);
    expect(find.text('已配置'), findsOneWidget);
    expect(find.text('未建立'), findsOneWidget);
    android.checks.addAll({'path': 'none', 'dns': false});
    await _tap(tester, '重新检查');
    expect(find.text('无网络'), findsOneWidget);
    expect(find.text('未检测到'), findsOneWidget);
    android.checks['data'] = false;
    await _tap(tester, '重新检查');
    expect(find.textContaining('区域数据不可读'), findsOneWidget);
    expect(android.calls.where((call) => call == 'diagnose'), hasLength(3));
    for (final method in [
      'authorize',
      'connect',
      'notificationSettings',
      'publicIp',
    ]) {
      expect(android.calls, isNot(contains(method)));
    }
  });

  testWidgets('检查失败可重试，直连不显示隧道验证和区域数据故障', (tester) async {
    final android = _Android()
      ..diagnosticError = true
      ..prepare(tester);
    android.snapshot.addAll({'phase': 'connected', 'id': '', 'mode': 'direct'});
    android.checks.addAll({'path': 'vpn', 'vpnInterface': true, 'data': false});
    await android.show(tester, android.settings);
    await _tap(tester, '网络诊断');
    expect(find.textContaining('无法读取本机网络状态'), findsOneWidget);
    android.diagnosticError = false;
    await _tap(tester, '重新检查');
    expect(find.text('云弦 VPN'), findsOneWidget);
    expect(find.text('当前模式不使用'), findsOneWidget);
    expect(find.text('已建立'), findsOneWidget);
    expect(find.text('最近隧道验证'), findsNothing);
  });

  testWidgets('系统已接入其他 VPN 时提供设置入口，不申请或替换授权', (tester) async {
    final android = _Android()..prepare(tester);
    android.snapshot.addAll({'authorized': true, 'otherVpn': true});
    await android.show(tester, android.settings);
    expect(find.text('其他 VPN'), findsOneWidget);
    await _tap(tester, 'VPN 授权');
    expect(android.calls, contains('vpnSettings'));
    expect(android.calls, isNot(contains('authorize')));
    expect(android.calls, isNot(contains('connect')));
  });

  testWidgets('区分未授予通知权限和单独关闭 VPN 通知渠道', (tester) async {
    final android = _Android()..prepare(tester);
    android.snapshot['notificationAccess'] = 'permission';
    await android.show(tester, android.settings);
    expect(find.text('未授权'), findsOneWidget);
    android.snapshot['notificationAccess'] = 'channel';
    await android.session.refresh();
    await tester.pumpAndSettle();
    expect(find.text('渠道关闭'), findsOneWidget);
    android.snapshot['notificationAccess'] = 'enabled';
    await _tap(tester, '连接通知');
    expect(find.text('已开启'), findsOneWidget);
  });

  testWidgets('正式设置页申请授权，已授权后进入系统设置并可管理连接通知', (tester) async {
    final android = _Android()..prepare(tester);
    await android.show(tester, android.settings);
    expect(find.text('去授权'), findsOneWidget);
    await _tap(tester, 'VPN 授权');
    expect(find.text('已授权'), findsOneWidget);
    await _tap(tester, 'VPN 授权');
    await _tap(tester, '连接通知');
    await android.session.refresh();
    await tester.pumpAndSettle();
    expect(find.text('已开启'), findsOneWidget);
    expect(
      android.calls,
      containsAllInOrder(['authorize', 'vpnSettings', 'notificationSettings']),
    );
    expect(android.calls, isNot(contains('connect')));
    await _tap(tester, '服务器配置');
    expect(find.text(_publicKey(1)), findsOneWidget);
  });

  testWidgets('服务器模式查询外网 IP 需要 IPv4 默认路由，手动发起并在断开时清除结果', (tester) async {
    final android = _Android()..prepare(tester);
    final session = android.session;
    await android.show(tester, android.settings);
    await _tap(tester, '外网 IP');
    expect(find.text('查询外网 IP'), findsNothing);
    android.snapshot['phase'] = 'connected';
    await session.refresh();
    await tester.pumpAndSettle();
    expect(find.text('查询外网 IP'), findsNothing);
    android.snapshot['phase'] = 'idle';
    await session.refresh();
    android.profile['allowedRoutes'] = '0.0.0.0/0';
    await session.saveProfile(android.profile);
    await tester.pumpAndSettle();
    expect(find.text('查询外网 IP'), findsNothing);
    android.snapshot['phase'] = 'connected';
    await session.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('api.ipify.org'), findsWidgets);
    expect(android.calls, isNot(contains('publicIp')));
    await _tap(tester, '查询外网 IP');
    expect(find.text('192.0.2.19'), findsOneWidget);
    expect(android.calls.where((item) => item == 'publicIp'), hasLength(1));
    android.snapshot['phase'] = 'idle';
    await session.refresh();
    await tester.pumpAndSettle();
    expect(find.text('192.0.2.19'), findsNothing);
  });

  testWidgets('正式流量和路由页展示当前会话、握手、实际地址与 DNS，不载入历史样本', (tester) async {
    final android = _Android();
    android.snapshot['phase'] = 'connected';
    android.snapshot['hits'] = [1, 0, 4, 0, 0, 7, 0, 0, 0, 0, 3];
    android.profile['dns'] = '10.0.0.53';
    android.prepare(tester);
    final session = android.session;
    await android.show(tester, () => VpnTrafficPage(session: session));
    for (final value in [
      '1.50 MB',
      '50.0 KB',
      '1.55 MB',
      '01:02:03',
      '37 ms',
      '2026-12-25 10:15:30',
    ]) {
      expect(find.text(value), findsOneWidget);
    }
    expect(find.text('近 7 天'), findsNothing);
    android.snapshot['rx'] = 2000000;
    await session.refresh();
    await tester.pumpAndSettle();
    expect(find.text('2.00 MB'), findsOneWidget);
    await android.show(tester, () => VpnRoutesPage(session: session));
    for (final value in ['10.0.0.7/32', '10.0.0.0/24', '10.0.0.53']) {
      expect(find.text(value), findsOneWidget);
    }
    expect(find.text('按应用分流'), findsOneWidget);
    expect(find.text('自定义域名'), findsOneWidget);
    expect(find.textContaining('加密 DNS'), findsOneWidget);
    expect(find.text('应用 · 直连'), findsOneWidget);
    expect(find.text('应用 · 个人服务器'), findsNothing);
    expect(find.text('4 次'), findsOneWidget);
    expect(find.text('域名 · 个人服务器'), findsOneWidget);
    expect(find.text('7 次'), findsOneWidget);
    expect(find.text('共享 IP 冲突 · 个人服务器'), findsOneWidget);
    expect(find.text('3 次'), findsOneWidget);
    expect(android.calls, isNot(contains('listApps')));
  });

  testWidgets('直连模式无需服务器，隐藏握手和延迟，手动查询云弦自身的外网 IP', (tester) async {
    final android = _Android()
      ..empty = true
      ..rules = {
        'mode': 'direct',
        'version': 2,
        'lan': false,
        'apps': [],
        'domains': [],
      };
    android.snapshot.addAll({
      'phase': 'connected',
      'mode': 'direct',
      'direct': true,
      'authorized': true,
      'hits': [0, 0, 0, 0, 0, 0, 0, 0, 0, 9, 0],
    });
    android.prepare(tester);
    final session = android.session;
    await android.show(tester, () => VpnTrafficPage(session: session));
    expect(find.text('直连中'), findsOneWidget);
    expect(find.text('最近握手'), findsNothing);
    expect(find.text('连接验证耗时'), findsNothing);
    expect(find.text('1.55 MB'), findsOneWidget);
    await android.show(tester, () => VpnRoutesPage(session: session));
    expect(find.text('9 次'), findsOneWidget);
    expect(find.text('隧道路由 · AllowedIPs'), findsNothing);
    await android.show(tester, android.settings);
    expect(find.text('云弦 Android 0.7.6'), findsOneWidget);
    await _tap(tester, '外网 IP');
    expect(find.textContaining('云弦自身'), findsOneWidget);
    expect(android.calls, isNot(contains('publicIp')));
    await _tap(tester, '查询外网 IP');
    expect(find.text('192.0.2.19'), findsOneWidget);
  });

  testWidgets('显示与复制手机公钥，新增仅提交公开资料和已确认的路由参数', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      },
    );
    final session = await _open(tester);
    expect(find.text(session.devicePublicKey), findsOneWidget);
    await _tap(tester, '复制公钥');
    expect(copied, session.devicePublicKey);
    await _tap(tester, '添加服务器');
    await _type(tester, 'label', ' 个人服务器 ');
    await _type(tester, 'endpoint', '[2001:db8::1]:51900');
    await _type(tester, 'publicKey', _publicKey(3));
    await _type(tester, 'addresses', '10.0.0.7/32， fd00::7/128');
    await _type(tester, 'allowedRoutes', '0.0.0.0/0, ::/0');
    await _tap(tester, '保存并选用');
    expect(session.profiles.single, {
      'id': 'generated',
      'label': '个人服务器',
      'endpoint': '[2001:db8::1]:51900',
      'publicKey': _publicKey(3),
      'addresses': '10.0.0.7/32,fd00::7/128',
      'allowedRoutes': '0.0.0.0/0,::/0',
      'dns': '1.1.1.1',
      'probeHost': '1.1.1.1',
      'probePort': 443,
      'mtu': 1420,
      'persistentKeepalive': 25,
    });
  });

  testWidgets('编辑保留原路由与高级参数，拒绝手机公钥、非法端口及原生校验失败', (tester) async {
    final session = await _open(tester, populated: true);
    await _tap(tester, '甲');
    await _type(tester, 'publicKey', session.devicePublicKey);
    await _tap(tester, '保存并选用');
    expect(find.textContaining('请勿填写手机公钥'), findsOneWidget);
    await _type(tester, 'publicKey', _publicKey(5));
    await _type(tester, 'probePort', '0');
    await _tap(tester, '保存并选用');
    expect(find.textContaining('验证端口'), findsOneWidget);
    expect(session.saves, 0);
    await _type(tester, 'probePort', '443');
    session.error = '请将验证地址包含到路由中';
    await _tap(tester, '保存并选用');
    expect(find.text(session.error!), findsOneWidget);
    session.error = null;
    await _tap(tester, '高级设置');
    await _type(tester, 'persistentKeepalive', '0');
    await _tap(tester, '高级设置');
    await _tap(tester, '保存并选用');
    expect(session.profiles.last, {
      ..._profile('甲'),
      'probePort': 443,
      'persistentKeepalive': 0,
    });
  });

  testWidgets('切换服务器，删除时核对地址并支持取消与确认', (tester) async {
    final session = await _open(tester, populated: true);
    await _tap(tester, '乙');
    await _tap(tester, '设为当前服务器');
    expect(session.selectedId, '乙');
    await _tap(tester, '打开');
    await _tap(tester, '乙');
    await _tap(tester, '删除服务器');
    expect(find.textContaining('「乙」'), findsOneWidget);
    expect(find.text('vpn.example:51820'), findsWidgets);
    await _tap(tester, '取消');
    expect(session.profiles, hasLength(2));
    await _tap(tester, '删除服务器');
    await _tap(tester, '确认删除');
    expect(session.profiles.single['id'], '甲');
  });

  testWidgets('连接状态变化时已有编辑面板立即锁定，禁止新增、切换及删除', (tester) async {
    final session = await _open(tester, populated: true);
    await _tap(tester, '乙');
    session.lock();
    await tester.pumpAndSettle();
    expect(find.text('设为当前服务器'), findsNothing);
    expect(find.text('保存并选用'), findsNothing);
    expect(find.text('删除服务器'), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).readOnly,
      isTrue,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('添加服务器'), findsNothing);
  });

  testWidgets('窄屏大字和键盘下可保存，写入中不能重复提交', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final session = await _open(tester, populated: true);
    session.pending = Completer<void>();
    await _tap(tester, '甲');
    tester.view.viewInsets = const FakeViewPadding(bottom: 310);
    await tester.pumpAndSettle();
    await _type(tester, 'label', '已修改');
    await _tap(tester, '保存并选用');
    await _tap(tester, '保存并选用');
    expect(session.saves, 1);
    session.pending!.complete();
    await tester.pumpAndSettle();
    expect(session.profiles.last['label'], '已修改');
  });
}
