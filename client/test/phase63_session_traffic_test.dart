import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/rules_controller.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/system_signals.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/rules.dart';
import 'package:yunxian/domain/session.dart';

import 'support/fakes.dart';

void main() {
  late EventEngine engine;
  late StreamController<SystemSignal> signals;
  late ProviderContainer app;
  late SessionController session;
  SessionState current() => app.read(sessionProvider);
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  Future<void> ready(String stream) async {
    final plan = engine.plans.last;
    engine.controller.add(
      EngineReadyEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        mode: plan.mode,
        effectiveTun: plan.tun,
        effectiveProxy: plan.proxy,
        streamId: stream,
      ),
    );
    engine.pending.last.complete();
    await settle();
    expect(current().running, isTrue);
  }

  Future<void> sample(
    String stream,
    int sequence,
    int rx,
    int tx, {
    SessionPlan? plan,
    int? counter,
  }) async {
    plan ??= engine.plans.last;
    final end = DateTime.now().toUtc();
    engine.controller.add(
      EngineTrafficEvent(
        sessionId: plan.sessionId,
        revision: plan.revision,
        streamId: stream,
        sequence: sequence,
        startedAt: end.subtract(const Duration(seconds: 1)),
        sampledAt: end,
        rxDelta: rx,
        txDelta: tx,
        traffic: TrafficSnapshot(
          downBytesPerSecond: rx,
          upBytesPerSecond: tx,
          rxTotal: counter ?? rx,
          txTotal: tx,
        ),
      ),
    );
    await settle();
  }

  void totals(int rx, int tx, {int? history}) {
    expect(current().traffic.rxTotal, rx);
    expect(current().traffic.txTotal, tx);
    final days = app.read(usageProvider).ledger.days.values;
    expect(
      days.fold<int>(0, (sum, d) => sum + d.totalBytes),
      history ?? rx + tx,
    );
  }

  setUp(() async {
    engine = EventEngine();
    signals = StreamController<SystemSignal>.broadcast();
    app = ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        systemSignalStreamProvider.overrideWithValue(signals.stream),
      ],
    );
    session = app.read(sessionProvider.notifier);
    session.toggle();
    await ready('a');
    await sample('a', 1, 100, 20);
  });

  tearDown(() async {
    app.dispose();
    await signals.close();
    await engine.dispose();
  });

  test('默认 → 直连 → 全局保留起点和累计，尾采样只算一次，断开后开启全新会话', () async {
    final start = current().startedAt;
    final old = engine.plans.single;
    session.select(mode: RouteMode.direct);
    totals(100, 20);
    expect(current().traffic.downBytesPerSecond, 0);
    await sample('a', 2, 15, 3, plan: old, counter: 115);
    await sample('a', 2, 15, 3, plan: old, counter: 115);
    totals(115, 23);
    await ready('b');
    await sample('a', 3, 999, 999, plan: old);
    await sample('b', 1, 8, 5);
    totals(123, 28);
    session.select(mode: RouteMode.global);
    await ready('c');
    await sample('c', 1, 30, 6);
    totals(153, 34);
    expect(current().startedAt, start);
    expect(current().traffic.downBytesPerSecond, 30);
    expect(current().traffic.upBytesPerSecond, 6);
    await session.stop();
    expect(current().traffic.isEmpty, isTrue);
    session.toggle();
    await ready('d');
    await sample('a', 4, 999, 999, plan: old);
    await sample('d', 1, 9, 1);
    totals(9, 1, history: 197);
    expect(engine.plans.last.sessionId, isNot(old.sessionId));
  });

  test('双开关闭单入口沿用采样流，重复序号、计数器归零与规则重载不会重复累计', () async {
    session.select(tun: true);
    await ready('b');
    await sample('b', 1, 80, 6);
    session.select(proxy: false);
    await ready('b');
    await sample('b', 1, 80, 6);
    await sample('b', 2, 50, 2, counter: 130);
    await sample('b', 3, 3, 1);
    await sample('b', 2, 999, 999);
    totals(233, 29);
    expect(current().traffic.downBytesPerSecond, 3);
    expect(
      await app
          .read(rulesProvider.notifier)
          .saveRule(
            kind: RuleKind.domain,
            target: 'example.invalid',
            action: RuleAction.direct,
          ),
      isNull,
    );
    await ready('c');
    await sample('c', 1, 1, 1);
    totals(234, 30);
    session.select(tun: false);
    await settle();
    expect(current().phase, SessionPhase.idle);
    totals(0, 0, history: 264);
  });

  test('清除历史和不保留统计只影响账本，重连等待及恢复时延续本次累计', () async {
    final usage = app.read(usageProvider.notifier);
    await usage.clearHistory();
    await sample('a', 1, 100, 20);
    totals(100, 20, history: 0);
    await usage.setRetention(0);
    await sample('a', 2, 3, 4, counter: 103);
    final start = current().startedAt;
    signals.add(SystemSignal(SystemSignalKind.offline, at: DateTime.now()));
    await settle();
    expect(current().phase, SessionPhase.reconnecting);
    totals(103, 24, history: 0);
    signals.add(SystemSignal(SystemSignalKind.online, at: DateTime.now()));
    await settle();
    await ready('b');
    await sample('b', 1, 2, 1);
    await sample('b', 1, 2, 1);
    expect(current().startedAt, start);
    totals(105, 25, history: 0);
  });
}
