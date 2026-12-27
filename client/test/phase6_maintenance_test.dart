import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:yunxian/app/yunxian_app.dart';
import 'package:yunxian/application/extra_preferences.dart';
import 'package:yunxian/application/session_controller.dart';
import 'package:yunxian/application/system_signals.dart';
import 'package:yunxian/application/usage_controller.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/features/settings/network_dialog.dart';
import 'package:yunxian/infrastructure/mihomo/core_locator.dart';
import 'package:yunxian/infrastructure/platform/auto_start.dart';
import 'package:yunxian/infrastructure/platform/windows_registry.dart';
import 'package:yunxian/infrastructure/storage/event_log.dart';
import 'package:yunxian/infrastructure/storage/preferences.dart';
import 'package:yunxian/infrastructure/storage/usage_store.dart';

import 'support/fakes.dart';

class _LoadedLog extends EventLog {
  _LoadedLog(super.file, this.content);
  final String content;

  @override
  Future<String> recent() async => content;
}

void main() {
  late Directory root;
  late File file;
  late EventLog log;

  setUp(() {
    root = Directory.systemTemp.createTempSync('yunxian-phase6-');
    file = File('${root.path}/shared_preferences.json');
    log = EventLog(File('${root.path}/events.log'));
    SharedPreferences.setMockInitialValues({'loginAutoConnect': true});
  });

  tearDown(() async {
    await log.flush();
    SharedPreferences.setMockInitialValues({});
    root.deleteSync(recursive: true);
  });

  test('没有 Windows 路径时仍使用已注册的偏好存储', () async {
    final previous = SharedPreferencesStorePlatform.instance;
    final preferences = await openPreferences();
    expect(SharedPreferencesStorePlatform.instance, same(previous));
    expect(preferences.getBool('loginAutoConnect'), isTrue);
    expect(file.existsSync(), isFalse);
  });

  test('正常启动沿用原 Windows 应用支持目录，修改只覆盖对应项', () async {
    final directory = Directory('${root.path}/重定向/云弦')
      ..createSync(recursive: true);
    final legacy = File('${directory.path}/shared_preferences.json')
      ..writeAsStringSync(
        '{"flutter.retentionDays":90,"flutter.dark":true,"other":12}',
      );
    final preferences = await openPreferences(
      windowsSupportDirectory: () async => directory.path,
    );
    expect(preferences.getInt('retentionDays'), 90);
    expect(preferences.getBool('dark'), isTrue);
    await preferences.setBool('dark', false);
    expect(jsonDecode(legacy.readAsStringSync()), {
      'flutter.retentionDays': 90,
      'flutter.dark': false,
      'other': 12,
    });
    expect(file.existsSync(), isFalse);
    expect(directory.listSync().length, 1);
  });

  test('空文件、非法根对象和损坏保留期拒绝加载并保留原件', () async {
    for (final text in [
      '',
      '[]',
      '{"flutter.retentionDays":null}',
      '{"flutter.retentionDays":0.0}',
      '{"flutter.retentionDays":-1}',
      '{"flutter.retentionDays":"90"}',
    ]) {
      SharedPreferences.resetStatic();
      file.writeAsStringSync(text);
      await expectLater(
        openPreferences(windowsSupportDirectory: () async => root.path),
        throwsFormatException,
      );
      expect(file.readAsStringSync(), text);
    }
  });

  test('打开偏好后文件损坏，写入拒绝覆盖损坏文件', () async {
    final prefs = await openPreferences(
      windowsSupportDirectory: () async => root.path,
    );
    await prefs.setBool('dark', true);
    file.writeAsStringSync('broken');
    await expectLater(prefs.setBool('dark', false), throwsFormatException);
    expect(file.readAsStringSync(), 'broken');
  });

  test('关闭开机启动时保留后来被替换的同名值', () {
    final registry = MemoryRegistryStore();
    final registration = AutoStartRegistration(
      registry: registry,
      executablePath: r'C:\A\yunxian.exe',
    );
    for (final external in [
      const RegistryValue.string(r'"C:\B\yunxian.exe" --autostart'),
      const RegistryValue.string(r'"C:\A\yunxian.exe" --autostart --demo'),
      const RegistryValue.dword(1),
    ]) {
      expect(registration.setEnabled(true), isTrue);
      registry.write(windowsRunKey, yunxianAutoStartValue, external);
      expect(registration.setEnabled(false), isTrue);
      expect(registry.read(windowsRunKey, yunxianAutoStartValue), external);
    }
  });

  test('隔离偏好只读写指定目录，保留旧格式以及其它前缀', () async {
    final previous = SharedPreferencesStorePlatform.instance;
    file.writeAsStringSync('{"flutter.dark":true,"other":12}');
    final prefs = await openPreferences(
      dataOverride: root.path,
      windowsSupportDirectory: () => throw StateError('不应访问常规目录'),
    );
    expect(prefs.getKeys(), {'dark'});
    expect(prefs.getBool('dark'), isTrue);
    expect(prefs.getBool('loginAutoConnect'), isNull);
    await Future.wait([
      prefs.setInt('retentionDays', 90),
      prefs.setString('serverSelection', 'manual'),
      prefs.remove('dark'),
    ]);
    expect(jsonDecode(file.readAsStringSync()), {
      'other': 12,
      'flutter.retentionDays': 90,
      'flutter.serverSelection': 'manual',
    });
    SharedPreferences.resetStatic();
    final reopened = await openPreferences(dataOverride: root.path);
    expect(reopened.getInt('retentionDays'), 90);
    expect(reopened.getString('serverSelection'), 'manual');
    await reopened.clear();
    expect(jsonDecode(file.readAsStringSync()), {'other': 12});
    expect(await previous.getAll(), {'flutter.loginAutoConnect': true});
  });

  test('空隔离目录首次保存偏好，与另一目录互不影响', () async {
    final path = '${root.path}/全新 安装';
    final first = await openPreferences(dataOverride: path);
    expect(first.getKeys(), isEmpty);
    await first.setBool('dark', true);
    SharedPreferences.resetStatic();
    final second = await openPreferences(dataOverride: root.path);
    expect(second.getKeys(), isEmpty);
    expect(file.existsSync(), isFalse);
    expect(File('$path/shared_preferences.json').existsSync(), isTrue);
  });

  test('隔离目录错误或偏好损坏不会回退读取常规用户数据', () async {
    expect(
      () => AppPaths.resolve(environment: {'YUNXIAN_APP_DATA': ' '}),
      throwsFormatException,
    );
    await expectLater(openPreferences(dataOverride: ''), throwsFormatException);
    file.writeAsStringSync('{');
    await expectLater(
      openPreferences(dataOverride: root.path),
      throwsFormatException,
    );
    expect(file.readAsStringSync(), '{');
  });

  testWidgets('偏好不可用时不读取或清理统计原件，设置和流量显示修复提示', (tester) async {
    final history = File('${root.path}/usage.json')..writeAsStringSync('live');
    final backup = File('${history.path}.bak')..writeAsStringSync('backup');
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          preferencesUnavailableProvider.overrideWithValue(true),
          usageStoreProvider.overrideWithValue(UsageStore(history)),
          networkEngineProvider.overrideWithValue(engine),
        ],
        child: const YunxianApp(demo: false),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('shared_preferences.json'), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);
    await tester.tap(find.text('流量'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂停统计读写'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(YunxianApp)),
    );
    expect(container.read(usageProvider).retentionDays, 0);
    await container.read(usageProvider.notifier).shutdown();
    expect(history.readAsStringSync(), 'live');
    expect(backup.readAsStringSync(), 'backup');
  });

  testWidgets('主题类型损坏仍能启动，保存失败不会执行清除历史', (tester) async {
    file.writeAsStringSync(
      '{"flutter.dark":"invalid","flutter.retentionDays":90}',
    );
    final prefs = await tester.runAsync(
      () => openPreferences(dataOverride: root.path),
    );
    final engine = EventEngine();
    addTearDown(engine.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialRetentionProvider.overrideWithValue(90),
          networkEngineProvider.overrideWithValue(engine),
        ],
        child: YunxianApp(demo: false, preferences: prefs),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    file.writeAsStringSync('broken');
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '90 天'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '不保留').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认调整'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未更改历史'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(YunxianApp)),
    );
    expect(container.read(usageProvider).retentionDays, 90);
    expect(file.readAsStringSync(), 'broken');
  });

  testWidgets('演示切换为不保留不会修改正式统计保留时间', (tester) async {
    const original = '{"flutter.retentionDays":90}';
    file.writeAsStringSync(original);
    final prefs = await tester.runAsync(
      () => openPreferences(dataOverride: root.path),
    );
    await tester.pumpWidget(
      ProviderScope(child: YunxianApp(demo: true, preferences: prefs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '90 天'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '不保留').last);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextButton, '不保留'), findsOneWidget);
    expect(file.readAsStringSync(), original);
    expect(prefs!.getInt('retentionDays'), 90);
  });

  test('查看和复制只允许正常 UTC 事件及定义过的代码，过滤混入的原文', () async {
    log.record(
      RuntimeEvent.session,
      Outcome.failed,
      phase: SessionPhase.reconnecting,
      attempt: 3,
      failure: FailureCode.exitTimeout,
      step: FailureStep.verifyExit,
    );
    log.record(
      RuntimeEvent.network,
      Outcome.started,
      signal: SystemSignalKind.networkChanged,
    );
    log.record(RuntimeEvent.quota, Outcome.passed, threshold: 100);
    await log.flush();
    final valid = log.file!.readAsLinesSync();
    expect(valid, hasLength(3));
    const stamp = '2026-12-27T01:01:01.111Z';
    log.file!.writeAsStringSync(
      [
        'server=private.example',
        '$stamp core passed 192.0.2.1',
        '$stamp quota passed threshold=42%',
        '$stamp session failed attempt=1234567890123',
        '$stamp private failed',
        '$stamp diagnostics private',
        '$stamp server failed exit_timeout /secret',
        '$stamp network started userSignal',
        '2026-02-30T01:01:01.111Z login started',
        '${valid.first}\u0000',
      ].join('\n'),
      mode: FileMode.append,
    );
    expect(await log.recent(), valid.reversed.join('\n'));
  });

  test('筛选后限制为最近 100 行，损坏或异常大日志不回显', () async {
    final entries = [
      for (var n = 1; n <= 101; n++)
        '2026-12-27T01:01:01.123456Z session waiting reconnecting attempt=$n',
    ];
    log.file!.writeAsStringSync([...entries, 'unexpected'].join('\r\n'));
    expect(await log.recent(), entries.reversed.take(100).join('\n'));
    log.file!.writeAsStringSync('secret');
    expect(await log.recent(), '暂无可显示的日志。');
    log.file!.writeAsStringSync('X' * 70000);
    expect(await log.recent(), '日志大小异常。');
  });

  testWidgets('复制日志只发送已筛选的记录，不附带数据目录或诊断界面文字', (tester) async {
    const entry = '2026-12-27T01:01:01.123Z core passed';
    log.file!.writeAsStringSync('$entry\nprivate.example\n');
    final filtered = await tester.runAsync(log.recent);
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          eventLogProvider.overrideWithValue(_LoadedLog(log.file, filtered!)),
        ],
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () => showEventLog(context, ref),
              child: const Text('查看日志'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看日志'));
    await tester.pumpAndSettle();
    expect(find.text(log.file!.path), findsOneWidget);
    await tester.tap(find.text('复制日志'));
    await tester.pumpAndSettle();
    expect(copied, entry);
  });
}
