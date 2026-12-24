import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app/desktop.dart';
import 'app/yunxian_app.dart';
import 'application/rules_controller.dart';
import 'application/session_controller.dart';
import 'application/usage_controller.dart';
import 'infrastructure/demo/demo_engine.dart';
import 'infrastructure/mihomo/core_locator.dart';
import 'infrastructure/platform/single_instance.dart';
import 'infrastructure/storage/rule_repository.dart';
import 'infrastructure/storage/usage_store.dart';
import 'infrastructure/windows/windows_network_engine.dart';

// Kept alive for the lifetime of the process so the lock is not released.
// ignore: unused_element
SingleInstanceLock? _instanceLock;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final demo = args.contains('--demo');
  AppPaths? paths;
  try {
    paths = AppPaths.resolve();
  } catch (error) {
    debugPrint('云弦应用目录解析失败：$error');
  }
  if (Platform.isWindows && paths != null) {
    final lock = SingleInstanceLock(paths.instanceLockFile);
    try {
      if (!lock.tryAcquire()) exit(0);
      _instanceLock = lock;
    } on FileSystemException catch (error) {
      debugPrint('云弦无法锁定应用目录：${error.osError?.message ?? error.message}');
      paths = null;
    }
  }
  final preferences = await _loadPreferences();
  final desktop = await _configureWindow(demo);
  final outcome = args.contains('--demo-timeout')
      ? DemoOutcome.timeout
      : args.contains('--demo-failure')
      ? DemoOutcome.failure
      : DemoOutcome.success;
  NetworkEngine? engine;
  if (demo) {
    engine = DemoEngine(outcome: outcome);
  } else if (Platform.isWindows && paths != null) {
    try {
      engine = WindowsNetworkEngine(paths: paths);
    } catch (error) {
      debugPrint('云弦本机引擎初始化失败：$error');
    }
  }
  final autoReconnect = preferences?.getBool('autoReconnect') ?? true;
  final retention = switch (preferences?.getInt('retentionDays')) {
    0 => 0,
    90 => 90,
    _ => 30,
  };
  runApp(
    ProviderScope(
      overrides: [
        initialAutoReconnectProvider.overrideWithValue(autoReconnect),
        initialRetentionProvider.overrideWithValue(retention),
        if (engine != null) networkEngineProvider.overrideWithValue(engine),
        if (!demo && paths != null) ...[
          ruleRepositoryProvider.overrideWithValue(
            JsonRuleRepository(paths.rulesFile),
          ),
          usageStoreProvider.overrideWithValue(UsageStore(paths.usageFile)),
        ],
      ],
      child: YunxianApp(
        demo: demo,
        preferences: preferences,
        desktop: desktop,
        onAutoReconnectSaved: (value) {
          unawaited(
            (preferences?.setBool('autoReconnect', value) ??
                    Future.value(false))
                .then<void>(
                  (saved) {
                    if (!saved) debugPrint('云弦自动重连偏好写入失败');
                  },
                  onError: (Object error) {
                    debugPrint('云弦自动重连偏好写入失败：$error');
                  },
                ),
          );
        },
      ),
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
