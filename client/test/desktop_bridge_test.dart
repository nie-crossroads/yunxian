import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/infrastructure/demo/demo_engine.dart';

class _DelayedStopEngine extends DemoEngine {
  Completer<void>? finishStop;

  @override
  Future<RecoveryReport?> stop(int sessionId) async {
    await finishStop?.future;
    return super.stop(sessionId);
  }
}

void main() {
  testWidgets('托盘和窗口共用会话并清理退出', (tester) async {
    const tray = MethodChannel('tray_manager');
    const window = MethodChannel('window_manager');
    const codec = StandardMethodCodec();
    final messenger = tester.binding.defaultBinaryMessenger;
    final operations = <String>[];
    final exitCodes = <int>[];
    final engine = _DelayedStopEngine();
    var menuItems = <Map<Object?, Object?>>[];
    final tooltips = <String>[];

    messenger.setMockMethodCallHandler(tray, (call) async {
      operations.add('tray:${call.method}');
      final arguments = call.arguments;
      if (call.method == 'setContextMenu') {
        final menu = (arguments as Map)['menu'] as Map;
        menuItems = (menu['items'] as List).cast<Map<Object?, Object?>>();
      } else if (call.method == 'setToolTip') {
        tooltips.add((arguments as Map)['toolTip'] as String);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(window, (call) async {
      operations.add('window:${call.method}');
      if (call.method == 'isMinimized' || call.method == 'isFullScreen') {
        return false;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(tray, null);
      messenger.setMockMethodCallHandler(window, null);
    });

    Future<void> dispatch(MethodChannel channel, MethodCall call) async {
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(call),
        (result) {
          if (result != null) codec.decodeEnvelope(result);
        },
      );
      await tester.pump();
    }

    Map<Object?, Object?> item(String key) =>
        menuItems.singleWhere((item) => item['key'] == key);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          processExitProvider.overrideWithValue(exitCodes.add),
        ],
        child: const YunxianApp(demo: true, desktop: true),
      ),
    );
    await tester.pumpAndSettle();
    expect(tooltips.last, '云弦 · 未连接');
    final nav = tester.getRect(find.widgetWithText(TextButton, '设置'));
    final tools = tester.getRect(find.text('离线演示'));
    expect(tools.left, greaterThan(nav.right));
    await tester.dragFrom(
      Offset((nav.right + tools.left) / 2, nav.center.dy),
      const Offset(0, 60),
    );
    await tester.pump();
    expect(operations.last, 'window:startDragging');
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('统计保留时间'), findsOneWidget);
    await tester.tap(find.text('概览'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('最小化'));
    await tester.pump();
    expect(operations.last, 'window:minimize');
    await tester.tap(find.byTooltip('最大化'));
    await tester.pump();
    expect(operations.last, 'window:maximize');
    await dispatch(
      window,
      const MethodCall('onEvent', {'eventName': 'maximize'}),
    );
    await tester.tap(find.byTooltip('向下还原'));
    await tester.pump();
    expect(operations.last, 'window:unmaximize');
    await dispatch(
      window,
      const MethodCall('onEvent', {'eventName': 'unmaximize'}),
    );
    final toggleId = item('toggle')['id'];
    final exitId = item('exit')['id'];

    await tester.tap(find.byTooltip('连接'));
    await tester.pump();
    expect(tooltips.last, '云弦 · 正在连接');
    expect(item('toggle')['label'], '取消连接');
    expect(item('toggle')['id'], toggleId);

    await dispatch(tray, MethodCall('onTrayMenuItemClick', {'id': toggleId}));
    await tester.pump(const Duration(seconds: 1));
    expect(tooltips.last, '云弦 · 未连接');
    expect(find.text('未连接'), findsOneWidget);

    await dispatch(tray, MethodCall('onTrayMenuItemClick', {'id': toggleId}));
    await tester.pump(const Duration(seconds: 1));
    expect(tooltips.last, '云弦 · 已连接');
    expect(find.text('已连接'), findsOneWidget);
    expect(item('toggle')['label'], '断开连接');

    await tester.tap(find.byTooltip('关闭到托盘'));
    await tester.pump();
    expect(operations.last, 'window:close');
    await dispatch(window, const MethodCall('onEvent', {'eventName': 'close'}));
    expect(operations.last, 'window:hide');
    await dispatch(tray, const MethodCall('onTrayIconMouseDown'));
    expect(operations, containsAllInOrder(['window:show', 'window:focus']));

    final finishStop = engine.finishStop = Completer<void>();
    await tester.tap(find.byTooltip('断开连接'));
    await tester.pump();
    expect(tooltips.last, '云弦 · 正在断开');
    final exitClick = MethodCall('onTrayMenuItemClick', {'id': exitId});
    await dispatch(tray, exitClick);
    await dispatch(tray, exitClick);
    expect(operations, isNot(contains('tray:destroy')));
    expect(exitCodes, isEmpty);
    finishStop.complete();
    await tester.pumpAndSettle();
    expect(find.text('未连接'), findsOneWidget);
    expect(operations.last, 'tray:destroy');
    // `window:destroy` only posts WM_QUIT and leaves the window alive for
    // about ten seconds while the engine tears down. The app must request
    // process termination itself after restoring every owned setting.
    expect(operations, isNot(contains('window:destroy')));
    expect(exitCodes, [0]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
