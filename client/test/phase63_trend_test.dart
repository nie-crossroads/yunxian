import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/features/overview/overview.dart';

import 'support/fakes.dart';

List<List<double>> _trends(WidgetTester tester) => [
  for (final paint in tester.widgetList<CustomPaint>(find.byType(CustomPaint)))
    if (paint.painter case RateTrendPainter painter) painter.values,
];

Future<void> _activate(WidgetTester tester, EventEngine engine) async {
  await tester.tap(find.byTooltip('连接'));
  await tester.pump();
  engine.pending.last.complete();
  await tester.pumpAndSettle();
}

Future<EventEngine> _start(WidgetTester tester, {bool demo = false}) async {
  final engine = EventEngine();
  addTearDown(engine.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        initialRetentionProvider.overrideWithValue(0),
      ],
      child: YunxianApp(demo: demo),
    ),
  );
  await tester.pumpAndSettle();
  await _activate(tester, engine);
  return engine;
}

void _sample(EventEngine engine, int down, int up) {
  final plan = engine.plans.last;
  engine.controller.add(
    EngineTrafficEvent(
      sessionId: plan.sessionId,
      revision: plan.revision,
      traffic: TrafficSnapshot(downBytesPerSecond: down, upBytesPerSecond: up),
    ),
  );
}

void main() {
  testWidgets('实时趋势保留相同速率和空闲采样，切页与重绘不补点，断开清空', (tester) async {
    final engine = await _start(tester);
    expect(_trends(tester), isEmpty);
    _sample(engine, 2048, 0);
    await tester.pumpAndSettle();
    expect(_trends(tester), isEmpty);

    await tester.tap(find.text('流量'));
    await tester.pumpAndSettle();
    _sample(engine, 2048, 0);
    _sample(engine, 1024, 128);
    _sample(engine, 0, 64);
    await tester.pump(const Duration(seconds: 5));
    await tester.tap(find.text('概览'));
    await tester.pumpAndSettle();
    expect(_trends(tester), [
      [37, 37, 18.5, 0],
      [0, 0, 37, 18.5],
    ]);

    await tester.tap(find.text('直连'));
    await tester.pump();
    engine.pending.last.complete();
    await tester.pumpAndSettle();
    expect(_trends(tester).first, [37, 37, 18.5, 0]);
    await tester.tap(find.byTooltip('断开连接'));
    await tester.pumpAndSettle();
    expect(_trends(tester), isEmpty);
    await _activate(tester, engine);
    _sample(engine, 0, 0);
    _sample(engine, 0, 0);
    await tester.pumpAndSettle();
    expect(_trends(tester), [
      [0, 0],
      [0, 0],
    ]);
  });

  testWidgets('窄屏保留实时速率，放宽后显示最近 24 个采样并按窗口内峰值缩放', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(660, 576);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final engine = await _start(tester);
    _sample(engine, 1024 * 1024, 4096);
    for (var i = 1; i <= 24; i++) {
      _sample(engine, i * 1024, 0);
    }
    await tester.pumpAndSettle();
    expect(_trends(tester), isEmpty);
    expect(find.text('24.0'), findsOneWidget);
    tester.view.physicalSize = const Size(820, 560);
    await tester.pumpAndSettle();
    final lines = _trends(tester);
    expect(lines.first, hasLength(24));
    expect(lines.first.first, closeTo(37 / 24, 0.00001));
    expect(lines.first.last, 37);
    expect(lines.last, everyElement(0));
    _sample(engine, 1024 * 1024 - 1, 1024 * 1024 * 123);
    await tester.pumpAndSettle();
    final scroll = find.ancestor(
      of: find.text('分流模式'),
      matching: find.byType(Scrollable),
    );
    expect(tester.state<ScrollableState>(scroll).position.maxScrollExtent, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('演示模式仍显示原型曲线', (tester) async {
    await _start(tester, demo: true);
    final lines = _trends(tester);
    expect(lines.first, hasLength(24));
    expect(lines.first.last, 21);
    expect(lines.last.last, 27);
  });
}
