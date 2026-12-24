import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/rules_controller.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/rules.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/domain/usage.dart';
import 'package:yunxian/infrastructure/storage/rule_repository.dart';
import 'package:yunxian/infrastructure/storage/usage_store.dart';

import 'support/fakes.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Directory _tempDir() {
  final dir = Directory.systemTemp.createTempSync('yunxian-phase4-ui-');
  addTearDown(() {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Ignore transient Windows handles.
    }
  });
  return dir;
}

void main() {
  test('默认模式保存规则会自动应用已持久化的版本，全局模式下暂缓应用', () async {
    final dir = _tempDir();
    final repo = JsonRuleRepository(File('${dir.path}/rules.json'));
    final engine = EventEngine();
    addTearDown(engine.dispose);
    final container = ProviderContainer(
      overrides: [
        networkEngineProvider.overrideWithValue(engine),
        ruleRepositoryProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);
    final session = container.read(sessionProvider.notifier);
    await Future<void>.delayed(Duration.zero);
    final rules = container.read(rulesProvider.notifier);
    await rules.reload();
    session.toggle();
    expect(engine.plans.single.rulesVersion, 0);
    engine.pending.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(
      await rules.saveRule(
        kind: RuleKind.application,
        target: 'curl.exe',
        action: RuleAction.direct,
      ),
      isNull,
    );
    expect(engine.plans, hasLength(2));
    expect(engine.plans.last.rulesVersion, (await repo.load()).version);
    engine.pending.last.complete();
    await Future<void>.delayed(Duration.zero);
    session.select(mode: RouteMode.global);
    expect(engine.plans, hasLength(3));
    engine.pending.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(
      await rules.saveRule(
        kind: RuleKind.domain,
        target: 'example.test',
        action: RuleAction.server,
      ),
      isNull,
    );
    expect(engine.plans, hasLength(3));
    session.select(mode: RouteMode.rule);
    expect(engine.plans.last.rulesVersion, 2);
    engine.pending.last.complete();
  });

  testWidgets('规则页可增删应用与域名规则，保存并显示冲突优先级提示', (tester) async {
    final dir = _tempDir();
    final repo = JsonRuleRepository(File('${dir.path}/rules.json'));
    final usageStore = UsageStore(File('${dir.path}/usage.json'));
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          ruleRepositoryProvider.overrideWithValue(repo),
          usageStoreProvider.overrideWithValue(usageStore),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await _settle(tester);
    await _tap(tester, find.text('规则'));
    expect(find.textContaining('默认规则'), findsOneWidget);

    await _tap(tester, find.widgetWithText(OutlinedButton, '添加域名规则'));
    await tester.enterText(
      find.byKey(const ValueKey('rule-target-field')),
      'video.example',
    );
    await _tap(tester, find.widgetWithText(FilledButton, '保存'));
    await _settle(tester);
    expect(find.textContaining('*.video.example'), findsWidgets);
    expect(find.textContaining('规则版本 v1'), findsWidgets);
    var saved = PolicyRuleSet.decode(
      File('${dir.path}/rules.json').readAsStringSync(),
    );
    expect(saved.rules.single.target, 'video.example');

    await _tap(tester, find.widgetWithText(OutlinedButton, '添加应用规则'));
    await tester.enterText(
      find.byKey(const ValueKey('rule-target-field')),
      r'C:\Program Files\Demo\chrome.exe',
    );
    await _tap(tester, find.widgetWithText(FilledButton, '保存'));
    await _settle(tester);
    expect(find.textContaining('*.video.example'), findsWidgets);
    expect(find.textContaining('chrome.exe'), findsWidgets);
    expect(find.textContaining('优先于域名规则'), findsWidgets);
    expect(find.textContaining('规则版本 v2'), findsWidgets);
    saved = PolicyRuleSet.decode(
      File('${dir.path}/rules.json').readAsStringSync(),
    );
    expect(saved.rules, hasLength(2));
    expect(saved.rules.last.target, 'chrome.exe');

    // Delete confirmation removes the rule and bumps the version again.
    await tester.ensureVisible(find.byTooltip('删除 chrome.exe'));
    await tester.tap(find.byTooltip('删除 chrome.exe'));
    await tester.pumpAndSettle();
    expect(find.text('删除规则'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, '删除'));
    await _settle(tester);
    expect(find.textContaining('规则版本 v3'), findsWidgets);
    saved = PolicyRuleSet.decode(
      File('${dir.path}/rules.json').readAsStringSync(),
    );
    expect(saved.rules, hasLength(1));
    expect(find.textContaining('chrome.exe'), findsNothing);
  });

  testWidgets('规则页读取损坏文件时提示并保留备份，可重置', (tester) async {
    final dir = _tempDir();
    final file = File('${dir.path}/rules.json');
    file.writeAsStringSync('{broken');
    File('${file.path}.bak').writeAsStringSync('also broken');
    final repo = JsonRuleRepository(file);
    final usageStore = UsageStore(File('${dir.path}/usage.json'));
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          ruleRepositoryProvider.overrideWithValue(repo),
          usageStoreProvider.overrideWithValue(usageStore),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await _settle(tester);
    await _tap(tester, find.text('规则'));
    expect(find.textContaining('规则文件无法读取'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '重置规则文件'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, '重置规则文件'));
    await _settle(tester);
    expect(find.textContaining('规则文件无法读取'), findsNothing);
    expect(jsonDecode(file.readAsStringSync())['rules'], isEmpty);
  });

  testWidgets('流量页展示真实历史、应用排行、柱形明细与清空历史', (tester) async {
    final dir = _tempDir();
    final store = UsageStore(File('${dir.path}/usage.json'));
    final ledger = UsageLedger(retentionDays: 30);
    final now = DateTime.now();
    final today = ledger.todayKey(now);
    final yesterday = ledger.dateKeyFor(
      now.toUtc().subtract(const Duration(days: 1)),
    );
    const gb = 1024 * 1024 * 1024;
    ledger.days[today] = UsageDay(
      date: today,
      rxBytes: 2 * gb,
      txBytes: 500 * 1024 * 1024,
      apps: {
        'chrome.exe': AppUsage(rxBytes: 2 * gb, txBytes: 500 * 1024 * 1024),
      },
    );
    ledger.days[yesterday] = UsageDay(
      date: yesterday,
      rxBytes: gb,
      txBytes: 100 * 1024 * 1024,
      apps: {'code.exe': AppUsage(rxBytes: gb, txBytes: 100 * 1024 * 1024)},
    );
    await tester.runAsync(() => store.save(ledger));

    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          usageStoreProvider.overrideWithValue(store),
          initialRetentionProvider.overrideWithValue(30),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await _settle(tester);
    await _tap(tester, find.text('流量'));
    expect(find.textContaining('3.00 GB'), findsWidgets);
    expect(find.textContaining('应用排行 ·'), findsOneWidget);
    expect(find.text('chrome.exe'), findsOneWidget);
    expect(find.text('code.exe'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('usage-day-0')));
    await _tap(tester, find.byKey(const ValueKey('usage-day-0')));
    expect(find.textContaining('下载 2.00 GB'), findsOneWidget);
    expect(find.textContaining('上传 500.00 MB'), findsOneWidget);
    // Selecting today narrows the ranking to today's app only.
    expect(find.textContaining('应用排行 · '), findsOneWidget);
    expect(find.text('code.exe'), findsNothing);

    await tester.ensureVisible(find.widgetWithText(OutlinedButton, '清除历史'));
    await _tap(tester, find.widgetWithText(OutlinedButton, '清除历史'));
    expect(find.text('清除历史统计'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, '清除'));
    await _settle(tester);
    expect(find.textContaining('暂无统计'), findsOneWidget);
    expect(File('${dir.path}/usage.json').existsSync(), isFalse);
  });

  testWidgets('缩短保留期前说明将清除的历史，确认后立即清理并在流量页提示不保留', (tester) async {
    final dir = _tempDir();
    final store = UsageStore(File('${dir.path}/usage.json'));
    final ledger = UsageLedger(retentionDays: 30);
    final now = DateTime.now();
    final today = ledger.todayKey(now);
    final recent = ledger.cutoffDate(30, now);
    ledger.days[today] = UsageDay(
      date: today,
      rxBytes: 1000,
      txBytes: 100,
      apps: {'chrome.exe': AppUsage(rxBytes: 1000, txBytes: 100)},
    );
    if (recent != today) {
      ledger.days[recent] = UsageDay(date: recent, rxBytes: 500, txBytes: 50);
    }
    await tester.runAsync(() => store.save(ledger));
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkEngineProvider.overrideWithValue(engine),
          usageStoreProvider.overrideWithValue(store),
          initialRetentionProvider.overrideWithValue(30),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await _settle(tester);
    await _tap(tester, find.text('设置'));
    await _tap(tester, find.widgetWithText(TextButton, '30 天'));
    await _tap(tester, find.widgetWithText(TextButton, '不保留').last);
    expect(find.text('调整统计保留时间'), findsOneWidget);
    expect(find.textContaining('历史'), findsWidgets);
    expect(find.textContaining('不会恢复'), findsWidgets);
    await _tap(tester, find.widgetWithText(FilledButton, '确认调整'));
    await _settle(tester);
    expect(find.widgetWithText(TextButton, '不保留'), findsOneWidget);

    final repoContainer = ProviderScope.containerOf(
      tester.element(find.byType(YunxianApp)),
    );
    expect(repoContainer.read(usageProvider).retentionDays, 0);
    expect(repoContainer.read(usageProvider).ledger.days, isEmpty);

    await _tap(tester, find.text('流量'));
    expect(find.textContaining('当前保留期设置为“不保留”'), findsOneWidget);
    expect(find.textContaining('连接后显示实时活动连接'), findsOneWidget);
  });
}
