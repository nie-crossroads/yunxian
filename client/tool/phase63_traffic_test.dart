// Explicit Windows check from client/:
// flutter test --no-pub tool/phase63_traffic_test.dart
// All test requests use loopback. The existing userspace wg-peer fixture
// binds an ephemeral wildcard UDP port, authorized for one temporary key.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/server_coordinator.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/storage/usage_store.dart';

import 'phase64_peer_support.dart';

void main() {
  test('真实内核切换分流模式时实时速率、累计流量与历史一致', () async {
    final engine = await createIsolatedEngine();
    final paths = engine.paths;
    var healthChecks = 0;
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    origin.listen((request) async {
      if (request.uri.path == '/health') {
        healthChecks++;
        request.response.statusCode = 204;
      } else {
        request.response.contentLength = request.contentLength;
        await request.response.addStream(request);
      }
      await request.response.close();
    });
    await registerLoopbackPeer(engine, origin.port, id: 'phase63');

    final history = UsageStore(paths.usageFile);
    final app = ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        serverCatalogProvider.overrideWithValue(engine.servers),
        usageStoreProvider.overrideWithValue(history),
      ],
    );
    final counters = <String, TrafficSnapshot>{};
    final events = engine.events.listen((event) {
      if (event is EngineTrafficEvent) counters[event.streamId] = event.traffic;
    });
    final controller = app.read(sessionProvider.notifier);
    addTearDown(() async {
      await controller.shutdown();
      app.dispose();
      await events.cancel();
    });
    await app.read(usageProvider.notifier).ready;
    SessionState state() => app.read(sessionProvider);
    Future<void> waitFor(bool Function(SessionState) done) async {
      final timer = Stopwatch()..start();
      while (!done(state())) {
        if (state().phase == SessionPhase.failed ||
            timer.elapsed.inSeconds > 30) {
          fail(
            '${state().mode.name} / ${state().phase.name} / '
            '${state().failure} / ${state().failure?.cause.runtimeType}',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }

    await waitFor((s) => s.engine != null);
    expect(state().engine!.ready, isTrue);
    final data = Uint8List(64 * 1024);
    DateTime? started;
    for (final mode in [RouteMode.rule, RouteMode.direct, RouteMode.global]) {
      final previous = state().traffic;
      final checks = healthChecks;
      if (started == null) {
        controller.toggle();
      } else {
        controller.select(mode: mode);
      }
      await waitFor((s) => s.running && s.effectiveMode == mode);
      started ??= state().startedAt!;
      expect(state().startedAt, started);
      expect(state().effectiveTun, isFalse);
      expect(engine.proxy.observe().hasEnabledProxy, isTrue);
      expect(
        healthChecks,
        mode == RouteMode.direct ? equals(checks) : greaterThan(checks),
      );
      expect(state().traffic.rxTotal, greaterThanOrEqualTo(previous.rxTotal));
      expect(state().traffic.txTotal, greaterThanOrEqualTo(previous.txTotal));

      var down = false;
      var up = false;
      final rates = app.listen(sessionProvider, (_, s) {
        down |= s.traffic.downBytesPerSecond > 0;
        up |= s.traffic.upBytesPerSecond > 0;
      });
      final client = HttpClient()
        ..findProxy = (_) => 'PROXY 127.0.0.1:${engine.mixedPort!}';
      try {
        final request = await client.postUrl(
          Uri.parse('http://127.0.0.1:${origin.port}/echo'),
        );
        request.contentLength = data.length;
        request.add(data);
        final response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        expect(
          await response.fold<int>(0, (n, bytes) => n + bytes.length),
          data.length,
        );
        await waitFor(
          (s) =>
              s.traffic.rxTotal >= previous.rxTotal + data.length &&
              s.traffic.txTotal >= previous.txTotal + data.length &&
              down &&
              up,
        );
      } finally {
        rates.close();
        client.close(force: true);
      }
      final total = app.read(usageProvider).ledger.weekTotals();
      expect(state().traffic.rxTotal, total.rxBytes);
      expect(state().traffic.txTotal, total.txBytes);
      stdout.writeln('${mode.name} rx=${total.rxBytes} tx=${total.txBytes}');
    }
    await controller.stop();
    expect(state().phase, SessionPhase.idle);
    expect(state().traffic.isEmpty, isTrue);
    expect(state().startedAt, isNull);
    expect(engine.proxy.observe().hasEnabledProxy, isFalse);
    expect(paths.journalFile.existsSync(), isFalse);
    await app.read(usageProvider.notifier).flush();
    final saved = (await history.load()).weekTotals();
    expect(counters, hasLength(3));
    expect(
      saved.rxBytes,
      counters.values.fold<int>(0, (n, t) => n + t.rxTotal),
    );
    expect(
      saved.txBytes,
      counters.values.fold<int>(0, (n, t) => n + t.txTotal),
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}
