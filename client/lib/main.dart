import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app/desktop.dart';
import 'app/yunxian_app.dart';
import 'application/session_controller.dart';
import 'infrastructure/demo/demo_engine.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final demo = args.contains('--demo');
  final preferences = await _loadPreferences();
  final desktop = await _configureWindow(demo);
  final outcome = args.contains('--demo-timeout')
      ? DemoOutcome.timeout
      : args.contains('--demo-failure')
      ? DemoOutcome.failure
      : DemoOutcome.success;
  runApp(
    ProviderScope(
      overrides: [
        if (demo)
          networkEngineProvider.overrideWithValue(DemoEngine(outcome: outcome)),
      ],
      child: YunxianApp(demo: demo, preferences: preferences, desktop: desktop),
    ),
  );
}

Future<SharedPreferences?> _loadPreferences() async {
  try {
    return await SharedPreferences.getInstance();
  } catch (error) {
    debugPrint('云弦偏好读取失败：$error');
    return null;
  }
}

Future<bool> _configureWindow(bool demo) async {
  if (!supportsDesktopBridge) return false;
  try {
    await windowManager.ensureInitialized();
    unawaited(
      windowManager.waitUntilReadyToShow(
        WindowOptions(
          size: const Size(820, 560),
          minimumSize: const Size(350, 350),
          center: true,
          titleBarStyle: TitleBarStyle.hidden,
          title: demo ? '云弦 · 离线演示' : '云弦',
        ),
        () async {
          await windowManager.show();
          await windowManager.focus();
        },
      ),
    );
    return true;
  } catch (error) {
    debugPrint('云弦窗口初始化失败：$error');
    return false;
  }
}
