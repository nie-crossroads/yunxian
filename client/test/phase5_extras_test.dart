import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/extra_preferences.dart';
import 'package:yunxian/application/monthly_quota.dart';
import 'package:yunxian/application/network_checks.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/system_signals.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/domain/usage.dart';
import 'package:yunxian/infrastructure/platform/auto_start.dart';
import 'package:yunxian/infrastructure/platform/public_ip.dart';
import 'package:yunxian/infrastructure/platform/system_monitor.dart';
import 'package:yunxian/infrastructure/storage/event_log.dart';

import 'package:yunxian/widgets/controls.dart';

import 'support/fakes.dart';

class _Engine extends EventEngine {
  @override
  int? mixedPort;
  Completer<RecoveryReport>? recovery;
  bool conflict = false;

  @override
  void checkIdleProxy() {
    if (conflict) throw StateError('private-host.example');
  }

  @override
  Future<RecoveryReport> recoverPending() =>
      recovery?.future ?? super.recoverPending();
}

class _Client extends PublicIpClient {
  final ports = <int?>[];
  bool dns = true;
  Completer<PublicIp>? waiting;

  @override
  Future<bool> resolveDns() async => dns;

  @override
  Future<PublicIp> lookup(int? mixedPort) async {
    ports.add(mixedPort);
    return waiting?.future ?? const PublicIp('203.0.113.88', 'AU');
  }
}

Future<void> _tick() => Future<void>.delayed(Duration.zero);

void main() {
  late _Engine engine;
  late _Client client;
  late FakeServerProber prober;
  late SharedPreferences preferences;
  late StreamController<SystemSignal> signals;
  late ProviderContainer container;
  late EventLog log;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    engine = _Engine();
    client = _Client();
    prober = FakeServerProber();
    signals = StreamController<SystemSignal>.broadcast();
    final root = Directory.systemTemp.createTempSync('yx-log-test-');
    log = EventLog(File('${root.path}/events.log'));
    addTearDown(() async {
      await engine.dispose();
      await signals.close();
      await log.flush();
      root.deleteSync(recursive: true);
    });
  });

  Future<SessionController> start({
    bool login = false,
    bool enabled = false,
  }) async {
    await preferences.setBool('loginAutoConnect', enabled);
    container = ProviderContainer(
      overrides: [
        loginLaunchProvider.overrideWithValue(login),
        preferencesProvider.overrideWithValue(preferences),
        networkEngineProvider.overrideWithValue(engine),
        systemSignalStreamProvider.overrideWithValue(signals.stream),
        publicIpClientProvider.overrideWithValue(client),
        serverCatalogProvider.overrideWithValue(
          MemoryServerCatalog([testServer('a')]),
        ),
        serverProberProvider.overrideWithValue(prober),
        eventLogProvider.overrideWithValue(log),
      ],
    );
    addTearDown(container.dispose);
    return container.read(sessionProvider.notifier);
  }

  test('普通启动即使偏好开启也不接管', () async {
    await start(enabled: true);
    await _tick();
    expect(engine.plans, isEmpty);
    expect(client.ports, isEmpty);
  });

  test('登录启动默认关闭，设置写入后不立即连接', () async {
    await start(login: true);
    await _tick();
    expect(
      await container.read(extrasProvider.notifier).setAutoConnect(true),
      isTrue,
    );
    expect(preferences.getBool('loginAutoConnect'), isTrue);
    expect(engine.plans, isEmpty);
  });

  test('登录启动等待恢复完成，仅连接一次，手动停止后不恢复', () async {
    engine.recovery = Completer();
    final control = await start(login: true, enabled: true);
    await _tick();
    expect(engine.plans, isEmpty);
    engine.recovery!.complete(const RecoveryReport.none());
    await _tick();
    expect(engine.plans.single.mode, RouteMode.rule);
    expect(engine.plans.single.proxy, isTrue);
    expect(engine.plans.single.tun, isFalse);
    expect(engine.plans.single.serverId, 'a');
    engine.pending.single.complete();
    await _tick();
    await control.stop();
    signals.add(const SystemSignal(SystemSignalKind.online));
    await _tick();
    expect(engine.plans, hasLength(1));
    expect(await log.recent(), contains('autoConnect started'));
  });

  test('登录恢复等待中手动停止取消延迟启动', () async {
    engine.recovery = Completer();
    final control = await start(login: true, enabled: true);
    await control.stop();
    engine.recovery!.complete(const RecoveryReport.none());
    await _tick();
    expect(engine.plans, isEmpty);
  });

  test('待恢复项阻止自动接入和公网查询', () async {
    engine.initialRecovery = RecoveryReport(
      items: const [
        RecoveryItemReport(
          kind: RecoveryItemKind.proxyEnable,
          state: RecoveryItemState.failed,
        ),
      ],
      time: DateTime.now(),
      hadJournal: true,
    );
    await start(login: true, enabled: true);
    await _tick();
    expect(container.read(sessionProvider).recoveryPending, isTrue);
    await container.read(networkChecksProvider).run(full: true);
    expect(engine.plans, isEmpty);
    expect(client.ports, isEmpty);
    expect(await log.recent(), contains('recovery_failed'));
  });

  test('离线登录只等待，首次联网开始一次尝试', () async {
    engine.recovery = Completer();
    await start(login: true, enabled: true);
    signals.add(const SystemSignal(SystemSignalKind.offline));
    await _tick();
    engine.recovery!.complete(const RecoveryReport.none());
    await _tick();
    expect(engine.plans, isEmpty);
    expect(container.read(sessionProvider).phase, SessionPhase.reconnecting);
    signals.add(const SystemSignal(SystemSignalKind.online));
    signals.add(const SystemSignal(SystemSignalKind.online));
    await _tick();
    expect(engine.plans, hasLength(1));
  });

  test('等待网络时关闭自动连接，恢复后不再启动', () async {
    engine.recovery = Completer();
    final control = await start(login: true, enabled: true);
    signals.add(const SystemSignal(SystemSignalKind.offline));
    await _tick();
    engine.recovery!.complete(const RecoveryReport.none());
    await _tick();
    expect(container.read(sessionProvider).phase, SessionPhase.reconnecting);
    control.cancelPendingLogin();
    await _tick();
    signals.add(const SystemSignal(SystemSignalKind.online));
    await _tick();
    expect(container.read(sessionProvider).phase, SessionPhase.idle);
    expect(engine.plans, isEmpty);
  });

  test('系统监测首次离线只报一次', () async {
    final monitor = SystemMonitor(
      probe: () async =>
          const SystemProbeSample(online: false, fingerprint: ''),
    );
    addTearDown(monitor.dispose);
    final events = <SystemSignal>[];
    monitor.signals.listen(events.add);
    await monitor.check();
    await monitor.check();
    await _tick();
    expect(events.single.kind, SystemSignalKind.offline);
  });

  test('解析 IPv4、IPv6 和地区，拒绝无效或内网地址', () {
    expect(PublicIp.parse('ip=203.0.113.5\r\nloc=AU\r\n').location, '澳大利亚');
    expect(PublicIp.parse('ip=2001:db8::1\nloc=BAD').countryCode, isNull);
    for (final raw in [
      'ip=127.0.0.1',
      'ip=10.0.0.1',
      'ip=fc00::1',
      'ip=bad',
      '<html>',
    ]) {
      expect(() => PublicIp.parse(raw), throwsFormatException);
    }
  });

  test('未连接诊断独立报告代理冲突和 DNS 失败，探测不改变选择且日志无地址', () async {
    engine.conflict = true;
    client.dns = false;
    await start();
    await _tick();
    final report = await container.read(networkChecksProvider).run(full: true);
    expect(report.where((r) => r.failed).map((r) => r.event), [
      RuntimeEvent.dns,
      RuntimeEvent.intake,
    ]);
    expect(client.ports, [null]);
    expect(prober.probeCalls, 1);
    expect(container.read(serverCoordinatorProvider).health, isEmpty);
    expect(engine.plans, isEmpty);
    final text = await log.recent();
    expect(text, contains('dns failed'));
    expect(text, isNot(contains('203.0.113')));
    expect(text, isNot(contains('private-host')));
  });

  test('连接后只使用真实端口，入口丢失时禁止直连回退', () async {
    final control = await start();
    await _tick();
    control.toggle();
    await _tick();
    engine.pending.single.complete();
    await _tick();
    engine.mixedPort = 12345;
    engine.exitProbe = () async => 33;
    final checks = container.read(networkChecksProvider);
    final report = await checks.run(full: true);
    expect(report.every((r) => r.outcome == Outcome.passed), isTrue);
    expect(prober.probeCalls, 0);
    engine.mixedPort = null;
    expect((await checks.run(full: false)).single.failed, isTrue);
    expect(client.ports, [12345]);
    expect(engine.stops, isEmpty);
  });

  test('已连接时诊断出口超时仅报告错误，入口通过且保持原会话', () async {
    final control = await start();
    await _tick();
    control.toggle();
    await _tick();
    engine.pending.single.complete();
    await _tick();
    engine.mixedPort = 12345;
    engine.exitProbe = () async => throw const EngineFailure(
      'private-server',
      code: FailureCode.exitTimeout,
      step: FailureStep.verifyExit,
      retryable: true,
    );
    final report = await container.read(networkChecksProvider).run(full: true);
    expect(
      report.singleWhere((r) => r.event == RuntimeEvent.server).outcome,
      Outcome.timeout,
    );
    expect(
      report.singleWhere((r) => r.event == RuntimeEvent.intake).outcome,
      Outcome.passed,
    );
    expect(container.read(sessionProvider).running, isTrue);
    expect(engine.stops, isEmpty);
    final recorded = await log.recent();
    expect(recorded, contains('server timeout exit_timeout'));
    expect(recorded, isNot(contains('private-server')));
  });

  test('查询期间切网时丢弃原出口结果，避免重复发起', () async {
    await start();
    await _tick();
    client.waiting = Completer();
    final checks = container.read(networkChecksProvider);
    final first = checks.run(full: false);
    expect((await checks.run(full: false)).single.outcome, Outcome.skipped);
    signals.add(const SystemSignal(SystemSignalKind.networkChanged));
    await _tick();
    client.waiting!.complete(const PublicIp('203.0.113.1', 'ZA'));
    expect((await first).single.outcome, Outcome.cancelled);
  });

  test('超时信息和引擎错误只记分类，日志到达上限后轮换', () async {
    await log.file!.writeAsString('x' * 65536);
    await start();
    await _tick();
    client.waiting = Completer();
    final future = container.read(networkChecksProvider).run(full: false);
    client.waiting!.completeError(TimeoutException('sensitive-endpoint'));
    expect((await future).single.outcome, Outcome.timeout);
    final text = await log.recent();
    expect(text, contains('publicIp timeout'));
    expect(text, isNot(contains('sensitive-endpoint')));
    expect(File('${log.file!.path}.1').existsSync(), isTrue);
  });

  testWidgets('开机自动连接可独立保存，额度输入校验与两级提醒', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final registry = MemoryRegistryStore();
    final registration = AutoStartRegistration(
      registry: registry,
      executablePath: 'yunxian.exe',
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preferencesProvider.overrideWithValue(preferences),
          autoStartRegistrationProvider.overrideWithValue(registration),
          networkEngineProvider.overrideWithValue(engine),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    Future<void> tap(Finder item) async {
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    final scope = ProviderScope.containerOf(
      tester.element(find.byType(YunxianApp)),
    );
    Finder toggle(String label) =>
        find.byWidgetPredicate((w) => w is LabeledSwitch && w.label == label);
    await tap(find.text('设置'));
    expect(tester.widget<LabeledSwitch>(toggle('开机自动连接')).onChanged, isNull);
    await tap(toggle('开机时启动'));
    await tap(toggle('开机自动连接'));
    expect(preferences.getBool('loginAutoConnect'), isTrue);
    expect(registration.isEnabled, isTrue);
    expect(engine.plans, isEmpty);
    await tap(find.text('设置额度'));
    await tester.enterText(find.byType(TextField), '0');
    await tap(find.text('保存'));
    expect(find.textContaining('请输入 1 至'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '1');
    await tap(find.text('保存'));
    expect(preferences.getInt('monthlyQuotaGB'), 1);
    final now = DateTime.now().toUtc();
    void add(int sequence, int bytes) => scope
        .read(usageProvider.notifier)
        .recordTraffic(
          EngineTrafficEvent(
            sessionId: 1,
            revision: 1,
            traffic: const TrafficSnapshot.zero(),
            streamId: 'a',
            sequence: sequence,
            startedAt: now,
            sampledAt: now.add(const Duration(milliseconds: 1)),
            rxDelta: bytes,
          ),
        );
    add(1, 800000000);
    await tester.pumpAndSettle();
    expect(find.textContaining('本月流量已达额度的 80%'), findsOneWidget);
    await tap(find.byTooltip('知道了'));
    add(2, 10);
    await tester.pumpAndSettle();
    expect(find.textContaining('本月流量已达额度'), findsNothing);
    add(3, 200000000);
    await tester.pumpAndSettle();
    await tap(find.text('查看流量'));
    expect(find.textContaining('本月流量已达额度的 100%'), findsOneWidget);
    expect(find.textContaining('1.00 / 1 GB'), findsOneWidget);
    await tap(find.text('设置'));
    await tap(find.text('调整额度'));
    await tap(find.text('关闭提醒'));
    expect(preferences.getInt('monthlyQuotaGB'), 0);
    expect(find.textContaining('本月流量已达额度'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('350 像素窄窗口外网 IP、诊断、日志和额度对话框', (tester) async {
    await tester.binding.setSurfaceSize(const Size(350, 350));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preferencesProvider.overrideWithValue(preferences),
          networkEngineProvider.overrideWithValue(engine),
          publicIpClientProvider.overrideWithValue(client),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    Future<void> tap(Finder item) async {
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tap(find.byTooltip('检测外网 IP（本机直连）'));
    expect(find.textContaining('203.0.113.88'), findsOneWidget);
    await tap(find.text('关闭'));
    await tap(find.text('设置'));
    await tap(find.text('一键诊断'));
    expect(find.text('系统 DNS'), findsOneWidget);
    expect(find.text('服务器出口'), findsOneWidget);
    await tap(find.text('重新检测'));
    expect(client.ports, hasLength(3));
    await tap(find.text('查看日志').last);
    expect(find.textContaining('当前环境未启用本地日志'), findsOneWidget);
    await tap(find.text('关闭').last);
    await tap(find.text('关闭'));
    await tap(find.text('设置额度'));
    expect(find.text('每月流量额度'), findsOneWidget);
    await tap(find.text('取消'));
    expect(tester.takeException(), isNull);
  });

  test('31 日保留本月额度，重启、重复清理、跨月、清除历史', () {
    final now = DateTime.utc(2026, 1, 31, 12);
    final ledger = UsageLedger(offsetOf: (_) => Duration.zero)
      ..trackQuota = true;
    ledger.days['2026-01-01'] = UsageDay(date: '2026-01-01', rxBytes: 20);
    ledger.days['2026-01-31'] = UsageDay(date: '2026-01-31', txBytes: 15);
    ledger.applyRetention(now: now);
    expect(ledger.days, hasLength(1));
    final copy = UsageLedger.decode(
      ledger.encode(),
      offsetOf: (_) => Duration.zero,
    );
    copy.applyRetention(now: now);
    expect(copy.quotaBytes(now: now), 35);
    expect(copy.quotaBytes(now: DateTime.utc(2026, 2)), 0);
    copy.clear();
    expect(copy.quotaBytes(now: now), 0);
    expect(copy.encode(), isNot(contains('quotaCarry')));
  });

  test('本月收发合计，80% 与 100% 边界，重复样本不累计，清除与不保留', () async {
    await start();
    final controller = container.read(usageProvider.notifier);
    final prefs = container.read(extrasProvider.notifier);
    expect(await prefs.setQuota(-1), isFalse);
    expect(await prefs.setQuota(1), isTrue);
    expect(preferences.getInt('monthlyQuotaGB'), 1);
    final now = DateTime.now().toUtc();
    void sample(int index, int bytes) => controller.recordTraffic(
      EngineTrafficEvent(
        sessionId: 1,
        revision: 1,
        traffic: const TrafficSnapshot.zero(),
        streamId: 'live',
        sequence: index,
        startedAt: now,
        sampledAt: now.add(const Duration(milliseconds: 1)),
        rxDelta: bytes ~/ 2,
        txDelta: bytes - bytes ~/ 2,
      ),
    );
    sample(1, 799999999);
    expect(container.read(monthlyQuotaProvider)?.threshold, 0);
    sample(2, 1);
    sample(2, bytesPerGB);
    expect(container.read(monthlyQuotaProvider)?.threshold, 80);
    sample(3, 200000000);
    expect(container.read(monthlyQuotaProvider)?.threshold, 100);
    await controller.clearHistory();
    expect(container.read(monthlyQuotaProvider)?.threshold, 0);
    await controller.setRetention(0);
    expect(container.read(monthlyQuotaProvider), isNull);
    expect(const MonthlyQuota('2026-01', 0, 0).threshold, 0);
  });
}
