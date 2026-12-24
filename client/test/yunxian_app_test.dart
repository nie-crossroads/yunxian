import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/infrastructure/demo/demo_engine.dart';
import 'package:yunxian/widgets/controls.dart';

Future<void> start(WidgetTester tester, {required bool demo}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (demo) networkEngineProvider.overrideWithValue(DemoEngine()),
      ],
      child: YunxianApp(demo: demo),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('保留期菜单支持键盘确认和取消', (tester) async {
    await start(tester, demo: true);
    await tap(tester, find.text('设置'));
    final trigger = find.widgetWithText(TextButton, '30 天');
    tester.widget<TextButton>(trigger).focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(find.text('90 天'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextButton, '不保留'), findsOneWidget);
    await tap(tester, find.widgetWithText(TextButton, '不保留'));
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextButton, '不保留'), findsOneWidget);
    expect(find.text('90 天'), findsNothing);
  });

  testWidgets('选择菜单与触发器等宽、选项带勾，靠近窗口底部时向上展开', (tester) async {
    await tester.binding.setSurfaceSize(const Size(872, 450));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await start(tester, demo: true);
    await tap(tester, find.text('规则'));
    final trigger = find.widgetWithText(TextButton, '跟随默认').first;
    await tester.ensureVisible(trigger);
    await tester.pumpAndSettle();
    final triggerRect = tester.getRect(trigger);
    await tap(tester, trigger);
    final item = find.widgetWithText(MenuItemButton, '个人服务器');
    final itemRect = tester.getRect(item);
    final lastItem = tester.getRect(
      find.widgetWithText(MenuItemButton, '直接连接'),
    );
    expect(triggerRect.width, 146);
    expect(itemRect.width, 136);
    expect(itemRect.height, 36);
    expect(itemRect.left - triggerRect.left, 5);
    expect(
      triggerRect.top - lastItem.bottom,
      11,
      reason: '分流触发器 $triggerRect，最后一个菜单项 $lastItem',
    );
    final selected = find.widgetWithText(MenuItemButton, '跟随默认').last;
    final check = find.descendant(
      of: selected,
      matching: find.byIcon(Icons.check),
    );
    expect(check, findsOneWidget);
    expect(
      tester.getRect(check).left,
      greaterThan(tester.getCenter(find.text('跟随默认').last).dx),
    );
    await tap(tester, item);
    expect(find.widgetWithText(TextButton, '个人服务器'), findsOneWidget);

    await tap(tester, find.text('设置'));
    final retention = find.widgetWithText(TextButton, '30 天');
    await tester.ensureVisible(retention);
    await tester.pumpAndSettle();
    final retentionRect = tester.getRect(retention);
    await tap(tester, retention);
    final above = tester.getRect(find.widgetWithText(MenuItemButton, '90 天'));
    expect(above.bottom, lessThan(retentionRect.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('方向键在菜单内移动并由回车确认', (tester) async {
    await start(tester, demo: true);
    await tap(tester, find.text('设置'));
    final trigger = find.widgetWithText(TextButton, '30 天');
    tester.widget<TextButton>(trigger).focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsNWidgets(3));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextButton, '90 天'), findsOneWidget);
    expect(find.byType(MenuItemButton), findsNothing);
  });

  testWidgets('Tab 关闭选择菜单并继续前进', (tester) async {
    await start(tester, demo: true);
    await tap(tester, find.text('设置'));
    final trigger = find.widgetWithText(TextButton, '30 天');
    tester.widget<TextButton>(trigger).focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsNWidgets(3));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsNothing);
    expect(
      FocusManager.instance.primaryFocus?.context?.widget,
      isNot(isA<TextButton>()),
    );
  });

  testWidgets('入口开关和连接取消保持会话状态一致', (tester) async {
    await start(tester, demo: true);
    final power = find.widgetWithIcon(IconButton, Icons.power_settings_new);
    expect(
      tester.getCenter(find.text('系统代理')).dx,
      lessThan(tester.getCenter(find.text('虚拟网卡')).dx),
    );
    final proxy = find.widgetWithText(LabeledSwitch, '系统代理');
    final tun = find.widgetWithText(LabeledSwitch, '虚拟网卡');
    expect(tester.widget<LabeledSwitch>(proxy).value, isTrue);
    expect(tester.widget<LabeledSwitch>(tun).value, isFalse);
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('IP 203.0.113.10 · 日本'), findsOneWidget);
    expect(find.text('请选择接入方式'), findsNothing);
    await tap(tester, find.widgetWithText(LabeledSwitch, '虚拟网卡'));
    expect(find.text('请选择接入方式'), findsNothing);
    await tap(tester, find.widgetWithText(LabeledSwitch, '系统代理'));
    expect(find.text('请选择接入方式'), findsNothing);
    await tap(tester, find.widgetWithText(LabeledSwitch, '虚拟网卡'));
    expect(find.text('请选择接入方式'), findsOneWidget);
    expect(tester.widget<IconButton>(power).onPressed, isNull);
    await tap(tester, find.widgetWithText(LabeledSwitch, '虚拟网卡'));
    await tap(tester, find.byTooltip('连接'));
    expect(find.text('正在连接'), findsOneWidget);
    expect(find.byTooltip('取消连接'), findsOneWidget);
    await tap(tester, find.byTooltip('取消连接'));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('未连接'), findsOneWidget);
    expect(find.byTooltip('连接'), findsOneWidget);
    await tap(tester, find.byTooltip('连接'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);
    await tap(tester, find.text('直连'));
    expect(find.text('直连模式 · 服务器未使用'), findsOneWidget);
    expect(find.text('38 ms'), findsNothing);
    await tap(tester, find.text('默认'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('38 ms'), findsOneWidget);
  });

  testWidgets('正常启动显示无配置状态及空统计', (tester) async {
    await start(tester, demo: false);
    expect(find.text('请先配置个人服务器'), findsOneWidget);
    expect(find.text('离线演示'), findsNothing);
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.power_settings_new),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, find.text('流量'));
    expect(find.textContaining('暂无统计'), findsOneWidget);
  });

  testWidgets('概览和规则共用模式，暂停后恢复应用规则', (tester) async {
    await start(tester, demo: true);
    await tap(tester, find.text('规则'));
    await tap(tester, find.text('跟随默认').first);
    await tap(tester, find.text('个人服务器').last);
    await tap(tester, find.text('概览'));
    await tap(tester, find.text('直连'));
    await tap(tester, find.text('规则'));
    expect(find.textContaining('暂停应用规则'), findsOneWidget);
    await tap(tester, find.text('默认'));
    expect(find.text('个人服务器'), findsOneWidget);
  });

  testWidgets('主题同步以及近 7 天和近 30 天柱形明细', (tester) async {
    await start(tester, demo: true);
    await tap(tester, find.byTooltip('切换深色主题'));
    await tap(tester, find.text('设置'));
    expect(find.byTooltip('切换浅色主题'), findsOneWidget);
    await tap(tester, find.text('流量'));
    await tap(tester, find.byKey(const ValueKey('usage-day-6')));
    expect(find.textContaining('GB · 上传'), findsOneWidget);
    await tap(tester, find.text('近 30 天'));
    expect(find.text('选择柱形可查看当天收发明细。'), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('usage-day-0')));
    expect(find.textContaining('GB · 上传'), findsOneWidget);
  });

  for (final width in [1440.0, 1024.0, 661.0, 660.0, 320.0]) {
    testWidgets('窗口宽度 $width 的四页布局', (tester) async {
      await tester.binding.setSurfaceSize(
        Size(width, width == 1440 ? 900 : 576),
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await start(tester, demo: true);
      for (final label in ['流量', '规则', '设置', '概览']) {
        await tap(tester, find.text(label));
        expect(tester.takeException(), isNull);
      }
    });
  }

  for (final scale in [1.25, 1.5]) {
    testWidgets('显示缩放 $scale 时四页和保留期菜单可用', (tester) async {
      tester.view.devicePixelRatio = scale;
      tester.view.physicalSize = const Size(1024, 576);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await start(tester, demo: true);
      for (final label in ['流量', '规则', '设置']) {
        await tap(tester, find.text(label));
        expect(tester.takeException(), isNull);
      }

      final trigger = find.widgetWithText(TextButton, '30 天');
      await tap(tester, trigger);
      final choice = find.text('90 天');
      expect(choice.hitTestable(), findsOneWidget);
      final menuItemBounds = tester.getRect(choice);
      final screenBounds = Offset.zero & (tester.view.physicalSize / scale);
      expect(screenBounds.contains(menuItemBounds.topLeft), isTrue);
      expect(screenBounds.contains(menuItemBounds.bottomRight), isTrue);
      await tap(tester, choice);
      expect(find.widgetWithText(TextButton, '90 天'), findsOneWidget);
      await tap(tester, find.text('概览'));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('默认窗口高度下概览页不需要纵向滚动', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await start(tester, demo: true);
    final overviewScrollable = find.ancestor(
      of: find.text('分流模式'),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(overviewScrollable).position;
    expect(position.maxScrollExtent, 0);
  });
}
