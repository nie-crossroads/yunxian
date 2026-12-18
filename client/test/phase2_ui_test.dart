import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/session_controller.dart';

import 'support/fakes.dart';

RecoveryReport _pending() => RecoveryReport(
  items: const [
    RecoveryItemReport(
      kind: RecoveryItemKind.proxyEnable,
      state: RecoveryItemState.failed,
      detail: '系统错误 5',
    ),
  ],
  time: DateTime.utc(2026, 12, 18),
  hadJournal: true,
);

void main() {
  testWidgets('现有页面显示真实引擎诊断、连接中状态和失败原因', (tester) async {
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [networkEngineProvider.overrideWithValue(engine)],
        child: const YunxianApp(demo: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('请先配置个人服务器'), findsOneWidget);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('本机引擎'), findsOneWidget);
    expect(find.text('v-test'), findsOneWidget);
    expect(find.text('Fake'), findsOneWidget);
    expect(find.text('自动重连'), findsWidgets);

    await tester.tap(find.text('概览'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('连接'));
    await tester.pump();
    expect(find.text('正在连接'), findsOneWidget);
    expect(find.text('正在准备本机内核并验证出口…'), findsOneWidget);
    expect(engine.plans, hasLength(1));

    engine.pending.single.completeError(
      const EngineFailure(
        '尚未配置个人服务器。请先登记本人部署的服务器。',
        code: FailureCode.serverMissing,
        step: FailureStep.prepare,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('连接失败'), findsOneWidget);
    expect(find.textContaining('尚未配置个人服务器'), findsOneWidget);
    expect(find.byTooltip('重试连接'), findsOneWidget);
  });

  testWidgets('启动恢复未完成时现有页面提供重试恢复入口', (tester) async {
    final engine = EventEngine()..initialRecovery = _pending();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [networkEngineProvider.overrideWithValue(engine)],
        child: const YunxianApp(demo: false),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('连接失败'), findsOneWidget);
    expect(find.textContaining('尚未恢复'), findsOneWidget);
    expect(find.byTooltip('重试恢复'), findsOneWidget);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('系统设置恢复'), findsOneWidget);
    expect(find.textContaining('系统代理开关'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '重试恢复'), findsOneWidget);
  });
}
