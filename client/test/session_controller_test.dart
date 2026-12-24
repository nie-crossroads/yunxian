import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/infrastructure/demo/demo_engine.dart';

class ControlledEngine extends NetworkEngine {
  final plans = <SessionPlan>[];
  final pending = <Completer<void>>[];
  final stops = <int>[];

  @override
  Future<void> activate(SessionPlan plan) {
    plans.add(plan);
    final request = Completer<void>();
    pending.add(request);
    return request.future;
  }

  @override
  Future<RecoveryReport?> stop(int sessionId) async {
    stops.add(sessionId);
    return null;
  }
}

void main() {
  late ControlledEngine engine;
  late ProviderContainer container;
  late SessionController controller;

  setUp(() {
    engine = ControlledEngine();
    container = ProviderContainer(
      overrides: [networkEngineProvider.overrideWithValue(engine)],
    );
    controller = container.read(sessionProvider.notifier);
  });
  tearDown(() => container.dispose());

  test('取消、重新连接和旧成功回调按会话隔离', () async {
    controller.toggle();
    controller.toggle();
    controller.toggle();
    engine.pending.first.complete();
    await Future<void>.value();
    expect(container.read(sessionProvider).phase, SessionPhase.connecting);
    engine.pending.last.complete();
    await Future<void>.value();
    expect(container.read(sessionProvider).phase, SessionPhase.running);
    expect(engine.plans.last.sessionId, isNot(engine.plans.first.sessionId));
    expect(engine.stops, [engine.plans.first.sessionId]);
  });

  test('关闭最后一个入口后旧结果失效，重新选择入口不会启动', () async {
    controller.select(proxy: true);
    controller.toggle();
    controller.select(tun: false);
    expect(engine.plans.last.proxy, isTrue);
    expect(engine.plans.last.tun, isFalse);
    controller.select(proxy: false);
    for (final request in engine.pending) {
      request.complete();
    }
    await Future<void>.value();
    expect(container.read(sessionProvider).phase, SessionPhase.idle);
    expect(controller.canToggle, isFalse);
    controller.select(tun: true);
    expect(container.read(sessionProvider).phase, SessionPhase.idle);
  });

  test('切换模式只接纳最新结果并恢复局域网选择和原会话计时', () async {
    controller.select(lan: false);
    controller.toggle();
    engine.pending.last.complete();
    await Future<void>.value();
    final started = container.read(sessionProvider).startedAt;
    controller.select(mode: RouteMode.direct);
    expect(engine.plans.last.lan, isTrue);
    controller.select(mode: RouteMode.global);
    engine.pending[1].completeError(const EngineFailure('过期错误'));
    engine.pending.last.complete();
    await Future<void>.value();
    expect(container.read(sessionProvider).startedAt, started);
    expect(container.read(sessionProvider).effectiveLan, isFalse);
    expect(container.read(sessionProvider).mode, RouteMode.global);
    expect(container.read(sessionProvider).phase, SessionPhase.running);
  });

  test('正常入口没有引擎时不可连接', () {
    final regular = ProviderContainer();
    addTearDown(regular.dispose);
    final actions = regular.read(sessionProvider.notifier);
    actions.toggle();
    expect(actions.canToggle, isFalse);
    expect(regular.read(sessionProvider).phase, SessionPhase.idle);
  });

  test('重复选择当前入口或分流模式不会重新启动会话', () async {
    controller.toggle();
    final connecting = container.read(sessionProvider);
    controller.select(tun: false, proxy: true, lan: true, mode: RouteMode.rule);
    expect(container.read(sessionProvider), same(connecting));
    expect(engine.plans, hasLength(1));

    engine.pending.single.complete();
    await Future<void>.value();
    final running = container.read(sessionProvider);
    controller.select(mode: RouteMode.rule);
    expect(container.read(sessionProvider), same(running));
    expect(engine.plans, hasLength(1));
    expect(engine.stops, isEmpty);
  });

  for (final outcome in [DemoOutcome.timeout, DemoOutcome.failure]) {
    testWidgets('模拟 ${outcome.name} 后显示失败原因', (tester) async {
      final demo = ProviderContainer(
        overrides: [
          networkEngineProvider.overrideWithValue(DemoEngine(outcome: outcome)),
        ],
      );
      addTearDown(demo.dispose);
      demo.read(sessionProvider.notifier).toggle();
      await tester.pump(const Duration(seconds: 3));
      expect(demo.read(sessionProvider).phase, SessionPhase.failed);
      expect(demo.read(sessionProvider).error, isNotEmpty);
    });
  }
}
