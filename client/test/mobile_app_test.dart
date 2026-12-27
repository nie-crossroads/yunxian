import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/mobile/components.dart';
import 'package:yunxian/mobile/demo_session.dart';
import 'package:yunxian/mobile/mobile_app.dart';

final _power = find.byKey(const ValueKey('power'));

Future<void> _start(
  WidgetTester tester, {
  Size size = const Size(360, 792),
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.padding = const FakeViewPadding(top: 32, bottom: 18);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(const MobileApp(demo: true));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label).last;
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _tab(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(ValueKey('tab-$key')));
  await tester.pumpAndSettle();
}

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  for (final (size, scale) in const [
    (Size(320, 640), 1.0),
    (Size(360, 740), 1.0),
    (Size(360, 792), 1.0),
    (Size(390, 844), 1.0),
    (Size(412, 915), 1.0),
    (Size(768, 1024), 1.0),
    (Size(740, 360), 1.0),
    (Size(320, 640), 1.4),
  ]) {
    testWidgets('Android $size × $scale 四页与系统安全区', (tester) async {
      await _start(tester, size: size, scale: scale);
      expect(find.text('已连接'), findsOneWidget);
      expect(tester.getTopLeft(find.text('云弦')).dy, greaterThanOrEqualTo(32));
      if (size.height > 600 && scale == 1) {
        expect(
          tester.getBottomLeft(find.text('本次流量')).dy,
          lessThanOrEqualTo(
            tester.getTopLeft(find.byKey(const ValueKey('tab-traffic'))).dy,
          ),
        );
      }
      for (final tab in ['traffic', 'rules', 'settings', 'overview']) {
        await _tab(tester, tab);
        expect(find.text('离线演示'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.tap(find.byTooltip('切换浅色模式'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('切换深色模式'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('底部导航按下和选中时无背景，图标和文字随选中状态变色，切页保留主题', (tester) async {
    await _start(tester);
    const dark = MobileColors(true), light = MobileColors(false);
    final home = find.byKey(const ValueKey('tab-overview'));
    final traffic = find.byKey(const ValueKey('tab-traffic'));
    void checkTab(Finder tab, Color expected) {
      final ink = tester.widget<InkWell>(tab);
      expect(ink.splashFactory, same(NoSplash.splashFactory));
      expect(ink.highlightColor, Colors.transparent);
      expect(ink.splashColor, Colors.transparent);
      Finder inside(Type type) =>
          find.descendant(of: tab, matching: find.byType(type));
      expect(inside(AnimatedContainer), findsNothing);
      expect(inside(DecoratedBox), findsNothing);
      expect(tester.widget<Glyph>(inside(Glyph)).color, expected);
      expect(tester.widget<Text>(inside(Text)).style?.color, expected);
    }

    checkTab(home, dark.jade);
    final press = await tester.startGesture(tester.getCenter(traffic));
    await tester.pump(const Duration(milliseconds: 150));
    checkTab(traffic, dark.soft);
    await press.up();
    await tester.pumpAndSettle();
    checkTab(home, dark.soft);
    checkTab(traffic, dark.jade);
    await tester.tap(find.byTooltip('切换浅色模式'));
    await tester.pumpAndSettle();
    checkTab(traffic, light.jade);
    await _tab(tester, 'overview');
    checkTab(home, light.jade);
    checkTab(traffic, light.soft);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('概览计时、取消与重连，切页和系统返回保留模式', (tester) async {
    await _start(tester);
    expect(find.text('01:26:08'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('01:26:09'), findsOneWidget);
    await tester.tap(_power);
    await tester.pumpAndSettle();
    expect(find.text('未连接'), findsOneWidget);
    await tester.tap(_power);
    await tester.pump();
    expect(find.text('正在连接'), findsOneWidget);
    await tester.tap(_power);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('未连接'), findsOneWidget);
    await tester.tap(_power);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    await _tap(tester, '直连');
    expect(find.text('直连中'), findsOneWidget);
    await _tab(tester, 'rules');
    expect(find.text('直连模式下始终开启'), findsOneWidget);
    await _tap(tester, '默认');
    await _back(tester);
    expect(find.text('已连接'), findsOneWidget);
    await _tap(tester, '本次流量');
    expect(find.text('流量统计'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('正在连接时打开示例地址，完成后面板刷新', (tester) async {
    await _start(tester);
    await tester.tap(_power);
    await tester.pumpAndSettle();
    await tester.tap(_power);
    await tester.pump();
    // Open the sheet before the simulated 1.5 s connection completes.
    await tester.tap(find.byKey(const ValueKey('tab-settings')));
    await tester.pump();
    await tester.tap(find.text('外网 IP'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('192.0.2.35'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('203.0.113.18'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('横屏键盘出现时保留域名输入，收起后能保存', (tester) async {
    await _start(tester, size: const Size(740, 360));
    await _tab(tester, 'rules');
    await _tap(tester, '添加域名');
    await tester.enterText(find.byType(TextFormField), 'test.example');
    tester.view.viewInsets = const FakeViewPadding(bottom: 230);
    await tester.pumpAndSettle();
    expect(find.text('test.example'), findsOneWidget);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    await _tap(tester, '保存规则');
    expect(find.text('test.example'), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('模拟授权可撤销、拒绝或允许，通知预览可断开', (tester) async {
    await _start(tester);
    await _tab(tester, 'settings');
    await _tap(tester, 'VPN 授权');
    await _tap(tester, '断开并模拟撤销授权');
    expect(find.text('未授权'), findsOneWidget);
    await _tab(tester, 'overview');
    await tester.tap(_power);
    await tester.pumpAndSettle();
    await _tap(tester, '拒绝');
    expect(find.text('未连接'), findsOneWidget);
    await tester.tap(_power);
    await tester.pumpAndSettle();
    await tester.tap(find.text('允许'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('已连接'), findsOneWidget);
    await _tab(tester, 'settings');
    await _tap(tester, '连接通知');
    await _tap(tester, '断开连接');
    await _back(tester);
    expect(find.text('未连接'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('服务器面板逐级返回、断开后切换、删除及校验重名', (tester) async {
    await _start(tester);
    await _tap(tester, '悉尼 · 个人服务器');
    await _tap(tester, '新加坡 · 备用服务器');
    expect(find.text('设为当前服务器'), findsNothing);
    await _back(tester);
    await _tap(tester, '断开后切换');
    await _tap(tester, '新加坡 · 备用服务器');
    await _tap(tester, '设为当前服务器');
    expect(find.text('新加坡 · 备用服务器'), findsOneWidget);
    await _tap(tester, '新加坡 · 备用服务器');
    await _tap(tester, '新加坡 · 备用服务器');
    await _tap(tester, '移除示例服务器');
    await _tap(tester, '移除');
    expect(find.text('悉尼 · 个人服务器'), findsOneWidget);
    await _tap(tester, '悉尼 · 个人服务器');
    await _tap(tester, '添加示例服务器');
    await tester.enterText(find.byType(TextField), '悉尼 · 个人服务器');
    await _tap(tester, '添加并选用');
    expect(find.text('请填写不同的服务器名称'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '本地演示');
    await _tap(tester, '添加并选用');
    expect(find.text('本地演示'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('设置连动主题、自动重连、诊断、地址和本次日志', (tester) async {
    await _start(tester);
    await _tab(tester, 'settings');
    await _tap(tester, '深色模式');
    expect(find.byTooltip('切换深色模式'), findsOneWidget);
    await _tap(tester, '自动重连');
    expect(
      tester.widget<MobileSwitch>(find.byType(MobileSwitch).first).value,
      isFalse,
    );
    await _tap(tester, '网络诊断');
    await _tap(tester, '查看示例');
    expect(find.text('203.0.113.18'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pumpAndSettle();
    await _tap(tester, '运行日志');
    expect(find.text('已连接悉尼服务器'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('清空服务器阻止默认模式连接，演示暂停时不累计流量', (tester) async {
    final session = DemoSession();
    final volume = session.volume;
    session.setVisible(false);
    await tester.pump(const Duration(seconds: 10));
    expect(session.volume, volume);
    session.setVisible(true);
    await tester.pump(const Duration(seconds: 2));
    expect(session.volume, isNot(volume));
    session.stop();
    for (final item in session.servers.toList()) {
      session.remove(item);
    }
    session.connect();
    expect(session.idle, isTrue);
    expect(session.server, isNull);
    session.dispose();
  });
}
