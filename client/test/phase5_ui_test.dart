import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/server_ports.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/server_selection.dart';
import 'package:yunxian/features/settings/server_settings_page.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/auto_start.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';
import 'package:yunxian/widgets/controls.dart';

import 'support/fakes.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

class _FailingRegistry extends MemoryRegistryStore {
  @override
  RegistryValue? read(String subKey, String name) {
    throw const RegistryException('read', 5);
  }

  @override
  void write(String subKey, String name, RegistryValue value) {
    throw const RegistryException('write', 5);
  }
}

LabeledSwitch _autoStartSwitch(WidgetTester tester) => tester.widget(
  find.byWidgetPredicate(
    (widget) => widget is LabeledSwitch && widget.label == '开机时启动',
  ),
);

void main() {
  testWidgets('设置页开机启动开关写入和移除当前用户启动项', (tester) async {
    final registry = MemoryRegistryStore();
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          autoStartRegistrationProvider.overrideWithValue(
            AutoStartRegistration(
              registry: registry,
              executablePath: r'C:\Apps\yunxian.exe',
            ),
          ),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();

    expect(find.textContaining('不自动连接'), findsOneWidget);
    expect(_autoStartSwitch(tester).value, isFalse);
    expect(_autoStartSwitch(tester).onChanged, isNotNull);

    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is LabeledSwitch && widget.label == '开机时启动',
      ),
    );
    await tester.pumpAndSettle();
    expect(_autoStartSwitch(tester).value, isTrue);
    expect(
      registry.read(windowsRunKey, yunxianAutoStartValue),
      const RegistryValue.string(r'"C:\Apps\yunxian.exe" --autostart'),
    );

    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is LabeledSwitch && widget.label == '开机时启动',
      ),
    );
    await tester.pumpAndSettle();
    expect(_autoStartSwitch(tester).value, isFalse);
    expect(registry.read(windowsRunKey, yunxianAutoStartValue), isNull);
  });

  testWidgets('无法写入开机启动项时恢复开关并提示检查注册表权限', (tester) async {
    final registry = _FailingRegistry();
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          autoStartRegistrationProvider.overrideWithValue(
            AutoStartRegistration(
              registry: registry,
              executablePath: r'C:\Apps\yunxian.exe',
            ),
          ),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is LabeledSwitch && widget.label == '开机时启动',
      ),
    );
    await tester.pumpAndSettle();
    expect(_autoStartSwitch(tester).value, isFalse);
    expect(find.textContaining('无法更新开机启动设置'), findsOneWidget);
  });

  testWidgets('单机服务器页不显示多机选择方式、批量测速和切换操作', (tester) async {
    final temp = Directory.systemTemp.createTempSync('yunxian-single-ui-');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final engine = WindowsNetworkEngine(
      paths: AppPaths(root: temp, coreDir: Directory('assets/core')),
    );
    final fake = EventEngine();
    addTearDown(fake.dispose);
    final prober = FakeServerProber();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(fake),
          serverCatalogProvider.overrideWithValue(
            MemoryServerCatalog([testServer('a', label: '单台服务器')]),
          ),
          serverProberProvider.overrideWithValue(prober),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: engine)),
      ),
    );
    await _settle(tester);

    expect(find.text('单台服务器'), findsWidgets);
    expect(find.textContaining('当前服务器'), findsWidgets);
    expect(find.textContaining('单机显示可用性与延迟'), findsOneWidget);
    expect(find.text('服务器选择'), findsNothing);
    expect(find.text('测试全部延迟'), findsNothing);
    expect(find.text('自动择优'), findsNothing);
    expect(find.text('设为当前'), findsNothing);
    expect(find.byWidgetPredicate((w) => w is Picker), findsNothing);
    expect(find.text('尚未测试延迟'), findsOneWidget);
  });

  testWidgets('多机服务器页展示选择方式、延迟探测与限量测速结果', (tester) async {
    final temp = Directory.systemTemp.createTempSync('yunxian-multi-ui-');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final engine = WindowsNetworkEngine(
      paths: AppPaths(root: temp, coreDir: Directory('assets/core')),
    );
    final fake = EventEngine();
    addTearDown(fake.dispose);
    final saverModes = <ServerSelectionMode>[];
    final prober = FakeServerProber();
    prober.onProbe = (profiles, timeout) async => [
      const ServerProbeResult(serverId: 'a', reachable: true, latencyMs: 85),
      const ServerProbeResult(serverId: 'b', reachable: true, latencyMs: 30),
    ];
    prober.onSpeedTest = (profile, maxBytes, maxDuration) async {
      return SpeedTestResult(
        serverId: profile.id,
        ok: true,
        bytes: 2 * 1024 * 1024,
        duration: const Duration(milliseconds: 500),
      );
    };
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(fake),
          serverCatalogProvider.overrideWithValue(
            MemoryServerCatalog([
              testServer('a', label: '主服务器'),
              testServer('b', label: '备用服务器', host: '192.0.2.2'),
            ]),
          ),
          serverProberProvider.overrideWithValue(prober),
          serverSelectionSaverProvider.overrideWithValue(saverModes.add),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: engine)),
      ),
    );
    await _settle(tester);

    expect(find.text('服务器选择'), findsOneWidget);
    expect(find.text('手动切换'), findsOneWidget);
    expect(find.text('测试全部延迟'), findsOneWidget);
    expect(find.text('主服务器'), findsWidgets);
    expect(find.text('备用服务器'), findsWidgets);
    expect(find.textContaining('当前服务器'), findsWidgets);
    expect(find.text('尚未测试延迟'), findsNWidgets(2));

    // 切换选择方式并持久化。
    final picker = find.byWidgetPredicate(
      (widget) => widget is Picker<ServerSelectionMode>,
    );
    expect(picker, findsOneWidget);
    await tester.tap(
      find.descendant(of: picker, matching: find.byType(TextButton)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(MenuItemButton, '自动择优'));
    await tester.pumpAndSettle();
    expect(saverModes, [ServerSelectionMode.auto]);
    expect(find.text('自动择优'), findsOneWidget);

    // 批量延迟测试刷新可用性与延迟，不改变手动/当前服务器顺序。
    await tester.tap(find.widgetWithText(OutlinedButton, '测试全部延迟'));
    await _settle(tester);
    expect(prober.probeCalls, 1);
    expect(find.textContaining('85 ms'), findsOneWidget);
    expect(find.textContaining('30 ms'), findsOneWidget);

    // 限量测速按每台服务器展示流量、耗时与上限说明。
    await tester.tap(find.widgetWithText(TextButton, '限量测速').first);
    await _settle(tester);
    expect(prober.speedCalls, 1);
    expect(find.textContaining('4.00 MB/s'), findsOneWidget);
    expect(find.textContaining('读取 2.00 MB'), findsOneWidget);
    expect(find.textContaining('上限 5 MB / 5 秒'), findsOneWidget);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ServerSettingsPage)),
    );
    final pool = container.read(serverCoordinatorProvider);
    expect(pool.mode, ServerSelectionMode.auto);
    expect(pool.profiles.first.label, '主服务器');
    expect(pool.selectedId, 'a');
    expect(pool.health['a']?.latencyMs, 85);
    expect(pool.health['b']?.latencyMs, 30);
    expect(pool.speedTest?.bytes, 2 * 1024 * 1024);
  });
}
