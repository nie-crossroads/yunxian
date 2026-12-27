// Run from client/ with flutter test --no-pub tool/phase64_failover_test.dart.
// Add --plain-name 在线切换 or --plain-name 冷启动 to run one check.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/server_selection.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/mihomo/server_prober.dart';
import 'package:yunxian/infrastructure/windows/windows_network_engine.dart';

import 'phase64_peer_support.dart';

// Only the WG fixture can reach its origin via the virtual destination below.
// Fail the HTTP exchange before headers. A 5xx can still count as reachable.
class _Origin {
  _Origin(this.id);
  final String id;
  bool online = true;
  bool dropNext = false;
  int dropped = 0;
  int answered = 0;
  Duration lag = Duration.zero;

  Future<void> start(WindowsNetworkEngine engine) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    http.listen((request) async {
      final response = request.response;
      response.persistentConnection = false;
      if (request.uri.path == '/health') {
        expect(request.uri.queryParameters['peer'], id);
        if (!online || dropNext) {
          dropNext = false;
          dropped++;
          (await response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        if (lag > Duration.zero) await Future<void>.delayed(lag);
        answered++;
        response.statusCode = HttpStatus.noContent;
      } else {
        response.headers.set('X-Test-Peer', id);
        response.contentLength = request.contentLength;
        await response.addStream(request);
      }
      await response.close();
    });
    await registerLoopbackPeer(engine, http.port, id: id);
  }
}

void main() {
  late WindowsNetworkEngine engine;
  late ProviderContainer app;
  late SessionController control;
  late _Origin primary;
  final data = Uint8List(64 * 1024);
  SessionState state() => app.read(sessionProvider);

  Future<void> waitUntil(bool Function() done) async {
    final clock = Stopwatch()..start();
    while (!done()) {
      if (state().phase == SessionPhase.failed ||
          clock.elapsed.inSeconds > 45) {
        fail(
          'phase=${state().phase.name} failure=${state().failure?.code.id} '
          'peer=${state().serverLabel} health=${primary.answered}/${primary.dropped}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
  }

  Future<void> prepare({_Origin? backup, bool auto = false}) async {
    engine = await createIsolatedEngine();
    primary = _Origin('A');
    await primary.start(engine);
    if (backup != null) await backup.start(engine);
    final prober = MihomoServerProber(
      paths: engine.paths,
      keyStore: engine.keyStore,
    );
    addTearDown(prober.shutdown);
    app = ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        serverCatalogProvider.overrideWithValue(engine.servers),
        serverProberProvider.overrideWithValue(prober),
        initialServerSelectionProvider.overrideWithValue(
          backup == null
              ? ServerSelectionMode.manual
              : auto
              ? ServerSelectionMode.auto
              : ServerSelectionMode.failover,
        ),
        if (backup != null)
          serverHealthIntervalProvider.overrideWithValue(
            const Duration(milliseconds: 400),
          ),
      ],
    );
    control = app.read(sessionProvider.notifier);
    addTearDown(() async {
      await control.shutdown();
      app.dispose();
    });
    await waitUntil(() => state().engine != null);
    expect(state().engine!.ready, isTrue);
    control.select(mode: RouteMode.global, lan: false);
  }

  Future<void> verifyNewConnection(_Origin origin) async {
    await waitUntil(
      () =>
          state().running &&
          state().serverLabel == origin.id &&
          app.read(serverCoordinatorProvider).selectedId == origin.id,
    );
    expect(state().effectiveMode, RouteMode.global);
    expect(state().effectiveTun, isFalse);
    expect(engine.proxy.observe().hasEnabledProxy, isTrue);
    final before = state().traffic;
    final client = HttpClient()
      ..findProxy = (_) => 'PROXY 127.0.0.1:${engine.mixedPort!}';
    try {
      final request = await client.postUrl(
        Uri.parse('http://198.51.100.2:8080/echo'),
      );
      request.persistentConnection = false;
      request.followRedirects = false;
      request.contentLength = data.length;
      request.add(data);
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      expect(response.headers.value('X-Test-Peer'), origin.id);
      expect(
        await response.fold<int>(0, (n, bytes) => n + bytes.length),
        data.length,
      );
    } finally {
      client.close(force: true);
    }
    await waitUntil(
      () =>
          state().traffic.rxTotal >= before.rxTotal + data.length &&
          state().traffic.txTotal >= before.txTotal + data.length,
    );
    final total = app.read(usageProvider).ledger.weekTotals();
    expect(state().traffic.rxTotal, total.rxBytes);
    expect(state().traffic.txTotal, total.txBytes);
    stdout.writeln(
      'peer=${origin.id} rx=${total.rxBytes} tx=${total.txBytes} '
      'health_ok=${origin.answered} health_dropped=${origin.dropped}',
    );
  }

  Future<void> verifyStop() async {
    await control.stop();
    expect(state().phase, SessionPhase.idle);
    expect(state().traffic.isEmpty, isTrue);
    expect(engine.proxy.observe().hasEnabledProxy, isFalse);
    expect(engine.mixedPort, isNull);
    expect(engine.paths.journalFile.existsSync(), isFalse);
    expect(await engine.paths.runtimeDir.list().isEmpty, isTrue);
  }

  test('在线切换使用同一内核，首选故障后切换备用，恢复后切回', () async {
    final backup = _Origin('B');
    await prepare(backup: backup);
    control.toggle();
    await verifyNewConnection(primary);
    final started = state().startedAt!;
    final port = engine.mixedPort!;
    final stream = app.read(usageProvider).ledger.activeStreamId!;
    final interruptions = <String>[];
    final selected = ['A'];
    final continuity = app.listen(sessionProvider, (before, current) {
      if (before == null) return;
      if (!current.running ||
          current.startedAt != started ||
          current.reconnectAttempt != 0 ||
          engine.mixedPort != port ||
          app.read(usageProvider).ledger.activeStreamId != stream ||
          current.traffic.rxTotal < before.traffic.rxTotal ||
          current.traffic.txTotal < before.traffic.txTotal) {
        interruptions.add(current.phase.name);
      }
      if (current.serverLabel != selected.last) {
        selected.add(current.serverLabel ?? '?');
      }
    });
    primary.dropNext = true;
    await waitUntil(() => primary.dropped == 1);
    final answered = primary.answered;
    await waitUntil(() => primary.answered > answered);
    expect(selected, ['A'], reason: '单次故障不应切换');
    primary.online = false;
    await verifyNewConnection(backup);
    expect(primary.dropped, greaterThanOrEqualTo(3));
    final beforeRecovery = primary.answered;
    primary.online = true;
    await verifyNewConnection(primary);
    expect(primary.answered - beforeRecovery, greaterThanOrEqualTo(2));
    continuity.close();
    expect(selected, ['A', 'B', 'A']);
    expect(interruptions, isEmpty);
    await verifyStop();
    int checks() =>
        primary.answered + backup.answered + primary.dropped + backup.dropped;
    final afterStop = checks();
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(checks(), afterStop);
    expect(state().phase, SessionPhase.idle);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('两台都可用时，自动择优在连续两轮延迟优势后移动新连接', () async {
    final backup = _Origin('B')..lag = const Duration(milliseconds: 350);
    await prepare(backup: backup, auto: true);
    control.toggle();
    await verifyNewConnection(primary);
    final port = engine.mixedPort;
    final stream = app.read(usageProvider).ledger.activeStreamId;
    final started = state().startedAt;
    final before = primary.answered;
    primary.lag = backup.lag;
    backup.lag = Duration.zero;
    await verifyNewConnection(backup);
    expect(primary.answered - before, greaterThanOrEqualTo(2));
    expect(primary.dropped + backup.dropped, 0);
    expect(engine.mixedPort, port);
    expect(app.read(usageProvider).ledger.activeStreamId, stream);
    expect(state().startedAt, started);
    expect((await engine.servers.list()).first.id, 'A');
    await verifyStop();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('单机使用正式检查间隔，在线约 30 秒后自动检查并刷新时间', () async {
    await prepare();
    control.toggle();
    await waitUntil(() => state().running);
    final timer = Stopwatch()..start();
    DateTime? checked() =>
        app.read(serverCoordinatorProvider).healthFor('A')?.probedAt;
    final first = checked()!;
    final before = primary.answered;
    final port = engine.mixedPort;
    await waitUntil(
      () => primary.answered > before && checked()!.isAfter(first),
    );
    expect(timer.elapsed, greaterThan(const Duration(seconds: 29)));
    expect(primary.answered, before + 1);
    expect(engine.mixedPort, port);
    expect(state().running, isTrue);
    stdout.writeln(
      'period_ms=${timer.elapsedMilliseconds} health_ok=${primary.answered}',
    );
    await verifyStop();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('冷启动六轮及首次健康响应中断后自动复核', () async {
    await prepare();
    var passed = 0;
    for (var i = 1; i <= 7; i++) {
      final transient = i == 7;
      primary.dropNext = transient;
      final answered = primary.answered;
      final dropped = primary.dropped;
      final timer = Stopwatch()..start();
      control.toggle();
      await waitUntil(
        () => state().running || state().phase == SessionPhase.failed,
      );
      final ok =
          state().running &&
          state().serverLabel == primary.id &&
          primary.answered > answered;
      if (!transient && ok) passed++;
      stdout.writeln(
        'cold=$i transient=$transient ok=$ok ms=${timer.elapsedMilliseconds} '
        'health_ok=${primary.answered - answered} dropped=${primary.dropped - dropped} '
        'failure=${state().failure?.code.id}',
      );
      await verifyStop();
      if (transient) {
        expect(primary.dropped - dropped, 1);
        expect(ok, isTrue);
      }
    }
    expect(passed, 6);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
