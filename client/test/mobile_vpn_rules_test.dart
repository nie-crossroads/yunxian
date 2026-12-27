import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/mobile/components.dart';
import 'package:yunxian/mobile/vpn_rules.dart';

class _Host extends ChangeNotifier implements VpnRuleHost {
  @override
  VpnRules rules = const VpnRules();
  @override
  bool canEditRules = true;
  int requests = 0, saves = 0;
  String? appError, saveError;
  Completer<void>? pending;

  void lock() {
    canEditRules = false;
    notifyListeners();
  }

  @override
  Future<void> saveRules(VpnRules value) async {
    expect(canEditRules, isTrue);
    expect(value.version, rules.version);
    saves++;
    await pending?.future;
    if (saveError != null) throw FormatException(saveError!);
    rules = VpnRules.fromMap({...value.toMap(), 'version': rules.version + 1});
    notifyListeners();
  }

  @override
  Future<List<Map<String, dynamic>>> listApps() async {
    requests++;
    if (appError != null) throw FormatException(appError!);
    return [
      {
        'packageName': 'org.example.music',
        'label': '音乐',
        'icon': base64.decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
          '+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      },
      {'packageName': 'org.example.browser', 'label': '浏览器', 'icon': null},
    ];
  }
}

Future<_Host> _open(WidgetTester tester, {bool dark = false}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(320, 640);
  addTearDown(tester.view.reset);
  final host = _Host();
  addTearDown(host.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: MobileColors(dark).theme(),
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 15),
          child: VpnRulesPage(host: host),
        ),
      ),
    ),
  );
  return host;
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label).last;
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  test('规则默认值、版本和通道数据往返，应用图标不落盘，外部不能改写规则', () {
    const defaults = VpnRules();
    expect(defaults.toMap(), {
      'mode': 'rule',
      'lan': true,
      'version': 0,
      'apps': [],
      'domains': [],
    });
    final row = <Object?, Object?>{
      'label': '浏览器',
      'packageName': 'org.example.browser',
      'action': 'excluded',
      'icon': 'not persisted',
    };
    final value = VpnRules.fromMap({
      'mode': 'direct',
      'lan': false,
      'version': 41,
      'apps': [row],
      'domains': [
        {'domain': ' Example.COM. ', 'action': 'server'},
      ],
    });
    row.clear();
    expect(value.mode, RouteMode.direct);
    expect(value.effectiveLan, isTrue);
    expect(value.lan, isFalse);
    expect(value.version, 41);
    expect(value.domains, {'example.com': VpnRuleAction.server});
    expect(value.apps.values.single.action, VpnRuleAction.excluded);
    expect(value.apps.clear, throwsUnsupportedError);
    expect(value.domains.clear, throwsUnsupportedError);
    final map = value.toMap();
    expect((map['apps'] as List).single, {
      'label': '浏览器',
      'packageName': 'org.example.browser',
      'action': 'excluded',
    });
    expect(VpnRules.fromMap(map).toMap(), map);
  });

  test('拒绝无法识别的模式、无效策略及归一化后的域名重复', () {
    for (final invalid in [
      {'mode': 'unknown'},
      {'version': -1},
      {
        'domains': [
          {'domain': 'a.example', 'action': 'excluded'},
        ],
      },
      {
        'domains': [
          {'domain': 'a.example', 'action': 'server'},
          {'domain': 'A.EXAMPLE.', 'action': 'direct'},
        ],
      },
      {
        'apps': [
          {'packageName': 'org.example', 'label': '应用', 'action': 'unknown'},
        ],
      },
    ]) {
      expect(() => VpnRules.fromMap(invalid), throwsFormatException);
    }
  });

  testWidgets('模式切换保留局域网偏好，非默认模式暂停编辑，连接后所有设置只读', (tester) async {
    final host = await _open(tester);
    expect(host.requests, 0);
    await _tap(tester, '局域网直连');
    expect(host.rules.effectiveLan, isFalse);
    await _tap(tester, '直连');
    expect(host.rules.effectiveLan, isTrue);
    expect(host.rules.lan, isFalse);
    await _tap(tester, '局域网直连');
    await _tap(tester, '全局');
    expect(host.rules.effectiveLan, isFalse);
    await _tap(tester, '添加域名');
    await _tap(tester, '选择应用');
    expect(host.requests, 0);
    expect(find.byType(TextFormField), findsNothing);
    await _tap(tester, '默认');
    expect(host.rules.version, 4);
    host.lock();
    await tester.pumpAndSettle();
    expect(find.textContaining('请先断开'), findsOneWidget);
    await tester.tap(find.text('全局'), warnIfMissed: false);
    await _tap(tester, '局域网直连');
    await _tap(tester, '选择应用');
    expect(host.requests, 0);
    expect(host.saves, 4);
  });

  testWidgets('仅按需读取应用，按名称或包名搜索后设置出口，切回默认恢复策略', (tester) async {
    final host = await _open(tester, dark: true);
    expect(host.requests, 0);
    await _tap(tester, '选择应用');
    final search = find.byType(TextField);
    await tester.enterText(search, '浏览');
    await tester.pumpAndSettle();
    expect(find.text('org.example.browser'), findsOneWidget);
    expect(find.text('音乐'), findsNothing);
    await tester.enterText(search, 'MUSIC');
    await tester.pumpAndSettle();
    expect(find.text('org.example.browser'), findsNothing);
    await _tap(tester, '音乐');
    await _tap(tester, '完成');
    expect(host.requests, 1);
    expect(find.text('跟随默认'), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(MobileRow, '音乐'),
        matching: find.byType(Image),
      ),
      findsOneWidget,
    );
    for (final action in [
      VpnRuleAction.server,
      VpnRuleAction.direct,
      VpnRuleAction.excluded,
    ]) {
      await _tap(tester, '音乐');
      await _tap(tester, action.label);
      expect(host.rules.apps['org.example.music']?.action, action);
    }
    await _tap(tester, '全局');
    await _tap(tester, '默认');
    expect(find.text('不接入 VPN'), findsOneWidget);
    await _tap(tester, '选择应用');
    await _tap(tester, '音乐');
    await _tap(tester, '完成');
    expect(host.rules.apps, isEmpty);
  });

  testWidgets('应用列表失败可重试，编辑中连接则锁定，未保存的勾选不写回', (tester) async {
    final host = await _open(tester);
    host.appError = '应用列表暂不可用';
    await _tap(tester, '选择应用');
    expect(find.text(host.appError!), findsOneWidget);
    host.appError = null;
    await _tap(tester, '重试');
    expect(host.requests, 2);
    await _tap(tester, '浏览器');
    host.lock();
    await tester.pumpAndSettle();
    expect(find.text('完成'), findsNothing);
    expect(host.rules.apps, isEmpty);
    expect(host.saves, 0);
  });

  testWidgets('域名增改删、子域名、去重、键盘提交和原生校验错误', (tester) async {
    final host = await _open(tester);
    final field = find.byType(TextFormField);
    await _tap(tester, '添加域名');
    for (final bad in [
      '1.2.3.4',
      'https://example.com',
      '*.org',
      'a.-bad.test',
      'local',
    ]) {
      await tester.enterText(field, bad);
      await _tap(tester, '保存规则');
      expect(find.textContaining('有效域名'), findsOneWidget);
    }
    expect(host.saves, 0);
    await tester.enterText(field, ' Example.COM. ');
    await _tap(tester, '直接连接');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(host.rules.domains['example.com'], VpnRuleAction.direct);
    await _tap(tester, '添加域名');
    await tester.enterText(field, 'EXAMPLE.COM');
    await _tap(tester, '保存规则');
    expect(find.text('已存在相同域名'), findsOneWidget);
    await tester.enterText(field, 'mail.example.com');
    host.saveError = '保存规则失败';
    await _tap(tester, '保存规则');
    expect(find.text(host.saveError!), findsOneWidget);
    host.saveError = null;
    await _tap(tester, '保存规则');
    expect(host.rules.domains, {
      'example.com': VpnRuleAction.direct,
      'mail.example.com': VpnRuleAction.server,
    });
    await _tap(tester, 'mail.example.com');
    await tester.enterText(field, 'new.example.com');
    await _tap(tester, '保存规则');
    expect(host.rules.domains.containsKey('mail.example.com'), isFalse);
    await _tap(tester, 'new.example.com');
    await _tap(tester, '删除规则');
    expect(host.rules.domains.keys, ['example.com']);
  });

  testWidgets('窄屏大字和键盘下可编辑域名，写入期间不会重复提交', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final host = await _open(tester, dark: true);
    await _tap(tester, '添加域名');
    tester.view.viewInsets = const FakeViewPadding(bottom: 310);
    await tester.enterText(find.byType(TextFormField), '示例。测试');
    await tester.pumpAndSettle();
    host.pending = Completer<void>();
    final button = find.text('保存规则');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pump();
    await tester.tap(button, warnIfMissed: false);
    expect(host.saves, 1);
    host.pending!.complete();
    await tester.pumpAndSettle();
    expect(host.rules.domains.keys, ['示例.测试']);
  });
}
