import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider_windows/path_provider_windows.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app/desktop.dart';
import 'app/yunxian_app.dart';
import 'application/extra_preferences.dart';
import 'application/rules_controller.dart';
import 'application/server_coordinator.dart';
import 'application/server_ports.dart';
import 'application/session_controller.dart';
import 'application/system_signals.dart';
import 'application/usage_controller.dart';
import 'domain/server_selection.dart';
import 'infrastructure/demo/demo_engine.dart';
import 'infrastructure/mihomo/core_locator.dart';
import 'infrastructure/mihomo/server_prober.dart';
import 'infrastructure/platform/auto_start.dart';
import 'infrastructure/platform/single_instance.dart';
import 'infrastructure/platform/system_monitor.dart';
import 'infrastructure/platform/windows_registry.dart';
import 'infrastructure/storage/event_log.dart';
import 'infrastructure/storage/preferences.dart';
import 'infrastructure/storage/rule_repository.dart';
import 'infrastructure/storage/usage_store.dart';
import 'infrastructure/windows/windows_network_engine.dart';
import 'mobile/mobile_app.dart';

// Kept alive for the lifetime of the process so the lock is not released.
// ignore: unused_element
SingleInstanceLock? _instanceLock;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // Android manages its own VPN service and device key.
  if (Platform.isAndroid) {
    runApp(const MobileApp(demo: bool.fromEnvironment('YUNXIAN_DEMO')));
    return;
  }
  final demo = args.contains('--demo');
  final autoStartLaunch = args.contains(autoStartArgument);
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
  // A demo retention change must never purge real history on the next launch.
  final preferences = demo || paths == null ? null : await _loadPreferences();
  final desktop = await _configureWindow(demo, startHidden: autoStartLaunch);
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
  final autoReconnect = preferences?.get('autoReconnect') != false;
  final retention = switch (preferences?.get('retentionDays')) {
    0 => 0,
    90 => 90,
    _ => 30,
  };
  final selection = preferences?.get('serverSelection');
  final serverSelection = ServerSelectionMode.parse(
    selection is String ? selection : null,
  );
  AutoStartRegistration? autoStart;
  ServerCatalog? serverCatalog;
  ServerProber? serverProber;
  if (!demo && Platform.isWindows) {
    try {
      autoStart = AutoStartRegistration(
        registry: WindowsRegistryStore(),
        executablePath: Platform.resolvedExecutable,
      );
    } catch (error) {
      debugPrint('云弦开机启动项初始化失败：$error');
    }
  }
  if (engine is WindowsNetworkEngine) {
    serverCatalog = engine.servers;
    serverProber = MihomoServerProber(
      paths: engine.paths,
      locator: engine.locator,
      keyStore: engine.keyStore,
    );
  }
  final log = EventLog(
    !demo && paths != null ? File('${paths.logsDir.path}/events.log') : null,
  );
  var loginLaunch = false;
  if (autoStartLaunch && !demo) {
    try {
      loginLaunch = autoStart?.isEnabled == true;
    } catch (_) {
      log.record(RuntimeEvent.login, Outcome.failed);
    }
    log.record(
      RuntimeEvent.login,
      loginLaunch ? Outcome.started : Outcome.skipped,
    );
  }
  runApp(
    ProviderScope(
      overrides: [
        eventLogProvider.overrideWithValue(log),
        loginLaunchProvider.overrideWithValue(loginLaunch),
        if (!demo) preferencesProvider.overrideWithValue(preferences),
        if (!demo && preferences == null)
          preferencesUnavailableProvider.overrideWithValue(true),
        initialAutoReconnectProvider.overrideWithValue(autoReconnect),
        initialRetentionProvider.overrideWithValue(retention),
        initialServerSelectionProvider.overrideWithValue(serverSelection),
        serverSelectionSaverProvider.overrideWithValue((mode) {
          _savePreference(
            preferences?.setString('serverSelection', mode.name),
            '服务器选择方式',
          );
        }),
        autoStartRegistrationProvider.overrideWithValue(autoStart),
        serverCatalogProvider.overrideWithValue(serverCatalog),
        serverProberProvider.overrideWithValue(serverProber),
        if (!demo && Platform.isWindows)
          systemSignalStreamProvider.overrideWith((ref) {
            final monitor = SystemMonitor();
            ref.onDispose(monitor.dispose);
            monitor.start();
            return monitor.signals;
          }),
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
          _savePreference(
            preferences?.setBool('autoReconnect', value),
            '自动重连偏好',
          );
        },
      ),
    ),
  );
}

void _savePreference(Future<bool>? write, String label) {
  if (write == null) return;
  unawaited(
    write.then<void>(
      (saved) {
        if (!saved) debugPrint('云弦$label写入失败');
      },
      onError: (Object _) {
        debugPrint('云弦$label写入失败');
      },
    ),
  );
}

Future<SharedPreferences?> _loadPreferences() async {
  try {
    return await openPreferences(
      dataOverride: Platform.environment['YUNXIAN_APP_DATA'],
      windowsSupportDirectory: Platform.isWindows
          ? PathProviderWindows().getApplicationSupportPath
          : null,
    );
  } catch (_) {
    debugPrint('云弦偏好读取失败');
    return null;
  }
}

Future<bool> _configureWindow(bool demo, {bool startHidden = false}) async {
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
          skipTaskbar: startHidden,
        ),
        () async {
          if (startHidden) return;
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
