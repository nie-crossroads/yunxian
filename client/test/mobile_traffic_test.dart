import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/mobile/components.dart';
import 'package:yunxian/mobile/traffic.dart';

Future<MobileTraffic> _open(WidgetTester tester, {bool compact = false}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = compact
      ? const Size(320, 640)
      : const Size(390, 844);
  addTearDown(tester.view.reset);
  final traffic = MobileTraffic();
  addTearDown(traffic.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: MobileColors(compact).theme(),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: traffic,
          builder: (context, _) => SingleChildScrollView(
            padding: EdgeInsets.all(pagePadding(context)),
            child: TrafficPage(traffic: traffic),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return traffic;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('近 7 天和近 30 天按日期切换下载、上传与排行，重复点按恢复整段', (tester) async {
    await _open(tester);
    Finder bar(int i) => find.byKey(ValueKey('traffic-day-$i'));
    expect(find.text('44.50 GB'), findsOneWidget);
    expect(find.text('8.41 GB'), findsOneWidget);
    expect(find.text('19.05 GB'), findsOneWidget);
    expect(bar(7), findsNothing);
    await _tap(tester, bar(0));
    expect(find.text('下载 2.88 GB'), findsOneWidget);
    expect(find.text('上传 410.00 MB'), findsOneWidget);
    expect(find.text('1.18 GB'), findsOneWidget);
    await _tap(tester, find.text('近 30 天'));
    expect(find.text('查看整段'), findsNothing);
    await _tap(tester, bar(0));
    expect(find.text('下载 2.70 GB'), findsOneWidget);
    await _tap(tester, bar(29));
    expect(find.text('下载 7.72 GB'), findsOneWidget);
    expect(find.text('上传 1.25 GB'), findsOneWidget);
    await _tap(tester, bar(29));
    expect(find.text('查看整段'), findsNothing);
    await _tap(tester, find.text('近 7 天').first);
    await _tap(tester, bar(6));
    await _tap(tester, find.text('查看整段'));
    expect(find.text('19.05 GB'), findsOneWidget);
  });

  testWidgets('窄屏深色模式下从本月流量修改额度并关闭提醒', (tester) async {
    final traffic = await _open(tester, compact: true);
    await _tap(tester, find.text('本月流量'));
    await _tap(tester, find.text('50 GB'));
    expect(traffic.quota, 50);
    expect(find.text('/ 50 GB'), findsOneWidget);
    await _tap(tester, find.text('本月流量'));
    await _tap(tester, find.text('关闭'));
    expect(traffic.quota, 0);
    expect(find.text('设置月流量提醒'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('缩短保留时间必须确认，恢复保留后手动载入样例', (tester) async {
    final traffic = await _open(tester);
    final context = tester.element(find.byType(TrafficPage));
    final change = showPeriod(context, traffic);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('不保留'));
    await _tap(tester, find.text('取消'));
    expect(traffic.period, 30);
    await _tap(tester, find.text('不保留'));
    await _tap(tester, find.text('确认更改'));
    await change;
    expect(traffic.period, 0);
    expect(find.text('已暂停历史统计'), findsOneWidget);
    expect(find.text('应用排行'), findsNothing);
    await _tap(tester, find.text('调整保留时间'));
    await _tap(tester, find.text('90 天'));
    expect(traffic.period, 90);
    expect(find.text('暂无统计'), findsOneWidget);
    await _tap(tester, find.text('载入示例数据'));
    expect(find.text('应用排行'), findsOneWidget);
  });

  testWidgets('取消清除保留排行，确认后清除选中日期及统计', (tester) async {
    final traffic = await _open(tester);
    await _tap(tester, find.byKey(const ValueKey('traffic-day-0')));
    for (final action in ['取消', '清除']) {
      final context = tester.element(find.byType(TrafficPage));
      final clear = showClearHistory(context, traffic);
      await tester.pumpAndSettle();
      await _tap(tester, find.text(action));
      await clear;
      if (action == '取消') expect(find.text('应用排行'), findsOneWidget);
    }
    expect(find.text('暂无统计'), findsOneWidget);
    await _tap(tester, find.text('载入示例数据'));
    expect(find.text('查看整段'), findsNothing);
    expect(find.text('19.05 GB'), findsOneWidget);
  });
}
