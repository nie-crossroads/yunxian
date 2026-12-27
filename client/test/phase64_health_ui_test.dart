import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/server_selection.dart';
import 'package:yunxian/features/settings/server_settings_page.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/storage/event_log.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'support/fakes.dart';

class _KnownHealth extends ServerCoordinator {
  @override
  ServerPoolState build() => ServerPoolState(
    profiles: [testServer('a'), testServer('b')],
    loaded: true,
    selectedId: 'b',
    mode: ServerSelectionMode.failover,
    health: {
      'a': ServerHealth(
        serverId: 'a',
        reachable: false,
        detail: '连接失败',
        probedAt: DateTime(2026, 12, 26, 23, 59, 44).toUtc(),
      ),
      'b': ServerHealth(
        serverId: 'b',
        reachable: true,
        latencyMs: 42,
        probedAt: DateTime(2026, 12, 27, 0, 0, 15, 255),
      ),
    },
  );
}

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('yunxian-health-ui-');
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<ServerCoordinator> mount(
    WidgetTester tester, {
    bool single = false,
  }) async {
    final fake = EventEngine();
    addTearDown(fake.dispose);
    final engine = WindowsNetworkEngine(
      paths: AppPaths(root: root, coreDir: Directory('assets/core')),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(fake),
          if (single)
            serverCatalogProvider.overrideWithValue(
              MemoryServerCatalog([testServer('a')]),
            )
          else
            serverCoordinatorProvider.overrideWith(_KnownHealth.new),
        ],
        child: MaterialApp(home: ServerSettingsPage(engine: engine)),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(ServerSettingsPage)),
    ).read(serverCoordinatorProvider.notifier);
  }

  testWidgets('服务器配置按本地时间呈现每台最近检查，区分当前和首选', (tester) async {
    final coordinator = await mount(tester);
    expect(find.text('不可用 · 连接失败 · 最近检查 2026-12-26 23:59:44'), findsOneWidget);
    expect(
      find.text('可用 · 延迟 42 ms · 最近检查 2026-12-27 00:00:15'),
      findsOneWidget,
    );
    expect(find.textContaining(' · 首选服务器'), findsOneWidget);
    expect(find.textContaining(' · 当前服务器'), findsOneWidget);
    expect(find.textContaining('连续两轮可用后自动切回'), findsOneWidget);
    coordinator.reportActivated('a', 31);
    await tester.pumpAndSettle();
    expect(find.textContaining('可用 · 延迟 31 ms · 最近检查'), findsOneWidget);
    expect(find.textContaining('连接失败'), findsNothing);
  });

  testWidgets('窄屏切换策略时展示择优条件、手动限制和在线检查说明', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 576));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final coordinator = await mount(tester);
    coordinator.setMode(ServerSelectionMode.auto);
    await tester.pumpAndSettle();
    expect(find.textContaining('连续两轮延迟'), findsOneWidget);
    expect(find.textContaining('20%'), findsOneWidget);
    expect(find.textContaining('15 ms'), findsOneWidget);
    expect(find.textContaining('在线切换主要影响新连接'), findsOneWidget);
    coordinator.setMode(ServerSelectionMode.manual);
    await tester.pumpAndSettle();
    expect(find.textContaining('不自动切换'), findsOneWidget);
    expect(find.textContaining('在线切换主要影响新连接'), findsNothing);
    expect(find.textContaining('直连时暂停检查'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('单机显示检查周期和失联条件，未检查时不虚构时间', (tester) async {
    await mount(tester, single: true);
    expect(find.textContaining('间隔 30 秒'), findsOneWidget);
    expect(find.textContaining('连续两次检查失败'), findsOneWidget);
    expect(find.text('尚未测试延迟'), findsOneWidget);
    expect(find.textContaining('最近检查'), findsNothing);
    expect(find.text('服务器选择'), findsNothing);
  });

  test('健康检查和切换日志沿用事件白名单，保留旧记录并过滤额外地址', () async {
    final file = File('${root.path}/events.log');
    final log = EventLog(file);
    log.record(
      RuntimeEvent.exitProbe,
      Outcome.failed,
      attempt: 1,
      elapsedMs: 10001,
      status: 504,
    );
    log.record(
      RuntimeEvent.healthCheck,
      Outcome.failed,
      failure: FailureCode.exitTimeout,
    );
    log.record(RuntimeEvent.serverSwitch, Outcome.passed);
    await log.flush();
    final written = file.readAsLinesSync();
    expect(written, hasLength(3));
    expect(written.first, endsWith('attempt=1 elapsed_ms=10001 status=504'));
    expect(written[1], contains(' healthCheck failed exit_timeout'));
    expect(written.last, endsWith(' serverSwitch passed'));
    file.writeAsStringSync(
      '${written[1]} 192.0.2.8\n${written.last} server.example\n',
      mode: FileMode.append,
    );
    expect(await log.recent(), written.reversed.join('\n'));
  });
}
