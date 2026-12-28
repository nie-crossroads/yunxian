import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/mobile/components.dart';
import 'package:yunxian/mobile/vpn_usage.dart';

const _channel = MethodChannel('test/vpnHistory');

class _Phone {
  int keep = 90;
  bool empty = false;
  bool failed = false;
  int reads = 0;
  Completer<Map<String, Object>>? pending;
  Map<String, Object> get snapshot => {
    'today': '2026-12-31',
    'retention': keep,
    'monthBytes': empty ? 0 : 3030,
    'dates': empty ? [] : ['2026-11-01', '2026-12-15', '2026-12-31'],
    'days': empty
        ? {}
        : {
            for (final (day, app, bytes) in [
              ('2026-12-15', 'a', 2000),
              ('2026-12-31', 'b', 1000),
            ])
              day: {
                'rx': bytes,
                'tx': 15,
                'apps': {
                  app: {'rx': bytes, 'tx': 15},
                },
              },
          },
    'labels': {'a': '较早的应用', 'b': '今天的应用'},
    'revision': reads,
  };
  Future<Object?> handle(MethodCall call) async {
    if (failed) throw PlatformException(code: 'usage', message: '加密文件不可用');
    if (call.method == 'usage') {
      reads++;
      if (pending != null) return pending!.future;
    } else if (call.method == 'retainUsage') {
      keep = call.arguments as int;
      empty = empty || keep == 0;
    } else if (call.method == 'clearUsage') {
      empty = true;
    } else {
      throw UnsupportedError(call.method);
    }
    return snapshot;
  }

  Future<VpnUsage> open(WidgetTester tester, {bool settings = false}) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      handle,
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final usage = VpnUsage(_channel);
    addTearDown(usage.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: const MobileColors(true).theme(),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: UsagePanel(usage: usage, settings: settings),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return usage;
  }
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('真实账本只按当前区间和所选日期排行，小流量不显示成零', (tester) async {
    final phone = _Phone();
    final usage = await phone.open(tester);
    expect(find.text('今天的应用'), findsOneWidget);
    expect(find.text('较早的应用'), findsNothing);
    expect(find.text('上传 15 B'), findsWidgets);
    expect(find.text('载入示例数据'), findsNothing);
    usage.refreshIfVisible(1);
    expect(phone.reads, 1);
    await _tap(tester, find.text('近 30 天'));
    expect(find.text('较早的应用'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('较早的应用')).dy,
      lessThan(tester.getTopLeft(find.text('今天的应用')).dy),
    );
    await _tap(tester, find.byKey(const ValueKey('traffic-day-13')));
    expect(find.text('今天的应用'), findsNothing);
    expect(find.text('较早的应用'), findsOneWidget);
    await _tap(tester, find.byKey(const ValueKey('traffic-day-0')));
    expect(find.text('这段时间没有应用流量。'), findsOneWidget);
    await _tap(tester, find.text('查看整段'));
    expect(find.text('今天的应用'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('缩短保留时间预览日期，取消不写入，暂停后可恢复', (tester) async {
    final phone = _Phone();
    final usage = await phone.open(tester, settings: true);
    await _tap(tester, find.text('统计保留时间'));
    await _tap(tester, find.text('30 天'));
    expect(find.textContaining('2026-11-01'), findsOneWidget);
    await _tap(tester, find.text('取消'));
    expect(phone.keep, 90);
    await _tap(tester, find.text('不保留'));
    await _tap(tester, find.text('确认更改'));
    expect(phone.keep, 0);
    expect(usage.ledger!.days, isEmpty);
    await _tap(tester, find.text('统计保留时间'));
    await _tap(tester, find.text('30 天'));
    expect(phone.keep, 30);
    expect(usage.ledger!.days, isEmpty);
  });
  testWidgets('清除历史后晚到的旧读数不能恢复历史', (tester) async {
    final phone = _Phone();
    final usage = await phone.open(tester, settings: true);
    final old = phone.snapshot;
    phone.pending = Completer();
    final reading = usage.refresh();
    await tester.pump();
    await _tap(tester, find.text('清除历史统计'));
    await _tap(tester, find.text('清除'));
    expect(phone.empty, isTrue);
    phone.pending!.complete(old);
    await reading;
    await tester.pumpAndSettle();
    expect(usage.ledger!.days, isEmpty);
    expect(usage.monthBytes, 0);
  });
  testWidgets('读取失败可重试且不会加载演示数据', (tester) async {
    final phone = _Phone()..failed = true;
    await phone.open(tester);
    expect(find.text('历史统计暂不可用'), findsOneWidget);
    expect(find.text('应用排行'), findsNothing);
    phone.failed = false;
    await _tap(tester, find.text('重试'));
    expect(find.text('今天的应用'), findsOneWidget);
  });
}
